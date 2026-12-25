;;; google-colab.el --- Run Python cells on Google Colab -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Hitoshi Uchida <hitoshi.uchida@gmail.com>

;; Author: Hitoshi Uchida <hitoshi.uchida@gmail.com>
;; Version: 1.0
;; Keywords: tools
;; Package-Requires: ((emacs "29.1") (websocket "1.16"))
;; URL: https://github.com/shishimaru/google-colab.el
;; Assisted-by: Codex:gpt-6

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <http://www.gnu.org/licenses/>.

;;; Commentary:
;;
;; Install the Google Colab CLI and make `colab' available to Emacs.
;; Enable `google-colab-mode' in a Python buffer with # %% cell markers.
;; Each file uses its own session.  Use `google-colab-use-session' to share one.
;; Use `google-colab-auth' for Google Cloud authentication in the session.
;; Use `google-colab-drivemount' to authorize and mount Drive for the session.
;; Use # !command for Colab shell commands and # %%time first to time a cell.
;; The # !pip install form installs packages in the Colab kernel environment.
;; Plots appear as inline images below the cell.
;; Customize the shortcuts in your init file, for example:
;;
;; (with-eval-after-load 'google-colab
;;   (keymap-set google-colab-mode-map "C-c n" #'google-colab-next-cell))

;;; Code:

(require 'ansi-color)
(require 'cl-lib)
(require 'imenu)
(require 'seq)
(require 'subr-x)
(require 'url-http)

(declare-function make-term "term" (name program &optional startfile &rest switches))
(declare-function helm-comp-read "ext:helm-mode" (prompt collection &rest args))
(declare-function markdown-mode "ext:markdown-mode" ())
(declare-function markdown-heading-at-point "ext:markdown-mode" (&optional pos))
(declare-function markdown-link-at-pos "ext:markdown-mode" (pos))
(declare-function markdown-link-url "ext:markdown-mode" ())
(declare-function markdown-outline-level "ext:markdown-mode" ())
(declare-function markdown-table-at-point-p "ext:markdown-mode" ())
(declare-function markdown-table-begin "ext:markdown-mode" ())
(declare-function markdown-table-end "ext:markdown-mode" ())
(declare-function markdown-table-forward-cell "ext:markdown-mode" ())
(declare-function markdown-display-inline-images "ext:markdown-mode" ())
(declare-function markdown-code-block-at-point-p "ext:markdown-mode" (&optional pos))
(declare-function markdown-inline-code-at-point-p "ext:markdown-mode" (&optional pos))
(declare-function url-queue-retrieve "url-queue" (url callback &optional cbargs silent inhibit-cookies))
(defvar markdown-display-remote-images)
(defvar markdown-inline-image-overlays)
(defvar markdown-regex-link-inline)
(declare-function term-char-mode "term" ())
(declare-function websocket-open "websocket" (url &rest options))
(declare-function websocket-send-text "websocket" (websocket text))
(declare-function websocket-frame-text "websocket" (frame))
(declare-function websocket-close "websocket" (websocket))

(defgroup google-colab nil
  "Run Python cells in a Google Colab session."
  :group 'tools)

(eval-and-compile
  (let ((source (or load-file-name (bound-and-true-p byte-compile-current-file) buffer-file-name)))
    (require 'google-colab-output
             (when source
               (expand-file-name "google-colab-output" (file-name-directory source))))))

(defface google-colab-cell-separator-face
  '((t :extend t :inherit (font-lock-keyword-face google-colab-text-cell-face)))
  "Face for the # %% line that begins a Colab cell."
  :group 'google-colab)

(defface google-colab-cell-running-face
  '((((class color) (background dark)) :background "#105fc4" :extend t :inherit google-colab-cell-separator-face)
    (((class color) (background light)) :background "#a9ccf7" :extend t :inherit google-colab-cell-separator-face)
    (t :inherit google-colab-cell-separator-face))
  "Face for the separator of a running Colab cell."
  :group 'google-colab)

(defface google-colab-cell-succeeded-face
  '((((class color) (background dark)) :background "#175730" :extend t :inherit google-colab-cell-separator-face)
    (((class color) (background light)) :background "#d8efdc" :extend t :inherit google-colab-cell-separator-face)
    (t :inherit google-colab-cell-separator-face))
  "Face for the separator of a Colab cell that succeeded."
  :group 'google-colab)

(defface google-colab-cell-failed-face
  '((((class color) (background dark)) :background "#6a222b" :extend t :inherit google-colab-cell-separator-face)
    (((class color) (background light)) :background "#f6dbdc" :extend t :inherit google-colab-cell-separator-face)
    (t :inherit google-colab-cell-separator-face))
  "Face for the separator of a Colab cell that failed."
  :group 'google-colab)

(defface google-colab-cell-interrupted-face
  '((t :inherit google-colab-cell-separator-face))
  "Face for the separator of an interrupted Colab cell."
  :group 'google-colab)

(defface google-colab-text-cell-face
  '((((class color) (background dark)) :background "#121b3a" :foreground "gainsboro" :extend t)
    (((class color) (background light)) :background "#e8f0ff" :extend t)
    (t :extend t))
  "Face for Colab text cells that define sections."
  :group 'google-colab)

(defface google-colab-preview-guide-face
  '((t :foreground "gray30"))
  "Face for the vertical guide beside cells in a section."
  :group 'google-colab)

(defface google-colab-speed-key-face
  '((t :inherit font-lock-keyword-face :weight bold))
  "Face for key names in the Colab speed-key help."
  :group 'google-colab)

(defface google-colab-mode-line-connected-face
  '((t :inherit success))
  "Face for the connected Colab label and active runtime icon in the mode line."
  :group 'google-colab)

(defface google-colab-top-level-text-cell-face
  '((t :height (lambda (height) (+ height 100))))
  "Additional font size for top-level Colab section titles."
  :group 'google-colab)

(defface google-colab-subsection-text-cell-face
  '((t :height (lambda (height) (+ height 50))))
  "Additional font size for second-level Colab section titles."
  :group 'google-colab)

(defface google-colab-deep-section-title-face
  '((t :height (lambda (height) (+ height 25))))
  "Additional font size for third- and fourth-level Colab section titles."
  :group 'google-colab)

(defcustom google-colab-session-name nil
  "Explicit Colab session name, or nil to give each file its own session.
Use `google-colab-use-session' to set an override for the current buffer."
  :type '(choice (const :tag "Separate session per file" nil) string))

(defcustom google-colab-execution-timeout nil
  "Seconds Colab CLI can wait without output during execution.
A nil value uses the CLI default.  Zero disables the timeout."
  :type '(choice (const :tag "Use the Colab CLI default" nil)
                 (const :tag "No timeout" 0)
                 (number :tag "Seconds without output")))

(defcustom google-colab-local-packages nil
  "Additional local Python files or package directories to load in Colab.
Paths are relative to the current Python file.  Ordinary imports are
detected automatically.  For directories, send only Python source files."
  :type '(repeat string))

(defcustom google-colab-section-picker 'imenu
  "Interface used by `google-colab-imenu-section'.
Use Helm when selected and installed.  Otherwise use built-in Imenu."
  :type '(choice (const :tag "Built-in Imenu" imenu)
                 (const :tag "Helm" helm)))

(defcustom google-colab-show-note-images t
  "Automatically show local and HTTPS Markdown images in section notes."
  :type 'boolean)

(defcustom google-colab-use-speed-keys t
  "Enable Org-style speed keys in `google-colab-mode'.
Single-letter commands are active at the start of # %% cell markers."
  :type 'boolean)

(defvaralias 'google-colab-running-in-fringe 'google-colab-cell-status-in-fringe)

(defcustom google-colab-cell-status-in-fringe t
  "Show cell status indicators in the left fringe.
Set to nil to show indicators beside the cell separator.
Use inline indicators when the left fringe is unavailable."
  :type 'boolean)

(defcustom google-colab-notify-on-completion t
  "Send a desktop notification when a session's cell queue finishes or fails.
Notify when Emacs is unfocused or the pointer is outside Emacs."
  :type 'boolean)

(defcustom google-colab-notification-command nil
  "Command and arguments for desktop notifications.
Colab appends the notification title and body as two arguments.
A nil value prefers Dunst's dunstify and falls back to notify-send."
  :type '(choice (const :tag "Automatic (dunstify or notify-send)" nil)
                 (cons :tag "Custom command" (string :tag "Executable")
                       (repeat :tag "Arguments" string))))

(defconst google-colab--status-bitmap-width 8)

(when (fboundp 'define-fringe-bitmap)
  (define-fringe-bitmap 'google-colab-running
    [#xdb #xdb #xdb #xdb] nil google-colab--status-bitmap-width)
  (define-fringe-bitmap 'google-colab-succeeded
    [#x03 #x03 #x07 #x0e #xdc #xf8 #x70 #x20] nil google-colab--status-bitmap-width)
  (define-fringe-bitmap 'google-colab-failed
    [#xc3 #xe7 #x7e #x3c #x3c #x7e #xe7 #xc3] nil google-colab--status-bitmap-width)
  (define-fringe-bitmap 'google-colab-interrupted
    (make-vector 6 #x7e) nil google-colab--status-bitmap-width))

(defvar google-colab--imenu-history nil
  "Minibuffer history for the Colab Imenu picker.")

(defconst google-colab--default-status-symbols
  '(("Connected" ?✓ . ?+)
    ("Offline" ?○ . ?o)
    ("Checking" ?… . ?.)
    ("Unavailable" ?? . ??)
    ("Running" ?… . ?.)
    ("Idle" ?✓ . ?+)
    ("Interrupting" ?■ . ?!)
    ("Starting" ?↑ . ?^)
    ("Stopping" ?↓ . ?v)
    ("Restarting" ?↻ . ?~)
    ("Authenticating" ?◇ . ?a)
    ("Mounting Drive" ?↥ . ?d)
    ("Unknown" ?— . ?-))
  "Default mode-line icons and their ASCII fallbacks by status name.")

(defcustom google-colab-mode-line-status-symbols nil
  "Alist of status names and custom Colab mode-line icons.
Each value may be a character or a string.  For example,
`((\"Idle\" . ?·) (\"Running\" . \"Run\"))' changes two runtime icons.
States without a displayable override use their default icons."
  :type `(alist :key-type (choice ,@(mapcar (lambda (entry) (list 'const (car entry)))
                                           google-colab--default-status-symbols))
                :value-type (choice character string))
  :set (lambda (variable value)
         (set-default variable value)
         (force-mode-line-update t))
  :group 'google-colab)

(defvar google-colab--session-info (make-hash-table :test 'equal))
(defvar google-colab--last-cells (make-hash-table :test 'equal)
  "Markers for the last run started in each Colab session.")
(cl-defstruct (google-colab--entry (:constructor google-colab--make-entry))
  code start end cell badge section-run batch-size)

(defvar google-colab--queues (make-hash-table :test 'equal)
  "Pending runs by session.  A nil entry means the last run is still active.")
(defvar google-colab--local-package-setups (make-hash-table :test 'equal)
  "Successful local package setups by session.")
(defvar google-colab--pending-interrupts (make-hash-table :test 'equal))
(defvar google-colab--pending-auth (make-hash-table :test 'equal))
(defvar google-colab--auth-results (make-hash-table :test 'equal))
(defvar google-colab--compute-units nil)
(defvar google-colab--compute-unit-rate nil)
(defvar google-colab--mode-line-timer nil)
(defvar google-colab-mode)
(defvar-local google-colab--automatic-session nil)
(defvar-local google-colab--section-levels-before-change nil)
(defvar-local google-colab--section-guides nil)
(defvar-local google-colab--heading-cache nil)
(defvar-local google-colab--note-link-markup-visible nil)
(defvar google-colab--changing-section-levels nil)

(defconst google-colab--cell-marker "^#[ \t]*%%\\(?:[ \t]\\|$\\)")
(defconst google-colab--section-heading-format "^#[ \t]*%%%%[ \t]+\\(#%s\\)[ \t]+\\([^ \t\r\n].*\\)$")
(defconst google-colab--section-heading-regexp (format google-colab--section-heading-format "+"))
(defconst google-colab--directive "^#[ \t]*\\(?:![ \t]*\\([^ \t\n].*\\)\\|%%time[ \t]*\\)$")
(defun google-colab--session-name ()
  "Return the explicit or file-specific Colab session name for this buffer."
  (or google-colab-session-name
      (let* ((file (or buffer-file-truename buffer-file-name))
             (identity (or file (format "buffer:%d:%s" (emacs-pid) (buffer-name)))))
        (unless (equal identity (car google-colab--automatic-session))
          (let* ((base (if file (file-name-base file) (buffer-name)))
                 (label (string-trim (replace-regexp-in-string "[^a-zA-Z0-9_-]+" "-" base) "-+" "-+")))
            (setq google-colab--automatic-session
                  (cons identity (format "%s-%s" (if (string-empty-p label) "buffer" (truncate-string-to-width label 24))
                                         (substring (secure-hash 'sha256 identity) 0 12))))))
        (cdr google-colab--automatic-session))))

(defun google-colab--process-name (session)
  "Return the CLI process name for SESSION."
  (concat "google-colab:" session))

(defun google-colab--ensure-idle (session &optional command)
  "Signal a user error if SESSION is busy.
Allow an \"exec\" COMMAND to advance its own queue and a \"stop\" COMMAND
to proceed while an interrupt request is pending."
  (when (or (process-live-p (get-process (google-colab--process-name session)))
            (and (not (equal command "exec")) (not (eq (gethash session google-colab--queues 'idle) 'idle)))
            (gethash session google-colab--pending-auth)
            (and (not (equal command "stop")) (gethash session google-colab--pending-interrupts)))
    (user-error "A Colab command is already running in %s" session)))

(defun google-colab--execution ()
  "Return the Colab command process for the current buffer's session."
  (get-process (google-colab--process-name (google-colab--session-name))))

(defun google-colab--find-cell-marker (&optional backward limit skip-folded regexp)
  "Find a cell marker up to LIMIT, searching BACKWARD when non-nil.
With SKIP-FOLDED non-nil, skip markers inside folded Colab sections.
Use REGEXP to search for a particular kind of marker."
  (let ((search (if backward #'re-search-backward #'re-search-forward))
        (regexp (or regexp google-colab--cell-marker))
        marker)
    (while (and (not marker) (funcall search regexp limit t))
      (let ((start (match-beginning 0)))
        (unless (or (and skip-folded
                         (seq-some (lambda (overlay)
                                     (eq (overlay-get overlay 'invisible) 'google-colab-section))
                                   (overlays-at start)))
                    (save-excursion (nth 3 (syntax-ppss start))))
          (setq marker start))))
    marker))

(defun google-colab--font-lock-separator (limit)
  "Find a cell separator up to LIMIT and match its entire line."
  (when-let ((start (google-colab--find-cell-marker nil limit)))
    (goto-char start)
    (let* ((level (when (looking-at google-colab--section-heading-regexp)
                    (- (match-end 1) (match-beginning 1))))
           (end (min limit (line-beginning-position 2)))
           (title-beg (if level
                          (match-beginning 2)
                        (looking-at google-colab--cell-marker)
                        (goto-char (match-end 0))
                        (skip-chars-forward " \t" (line-end-position))
                        (point)))
           (title-end (min limit (save-excursion
                                   (end-of-line)
                                   (skip-chars-backward " \t\r" title-beg)
                                   (point)))))
      (goto-char end)
      (set-match-data (if (< title-beg title-end)
                          (google-colab--title-match-data (or level (1+ (or (cdr (google-colab--heading-before start)) 0)))
                                                          start end title-beg title-end)
                        (list start end)))
      t)))

(defun google-colab--cell-start ()
  "Return the start of the current cell, including its marker."
  (save-excursion
    (end-of-line)
    (or (google-colab--find-cell-marker t) (point-min))))

(defun google-colab--cell-bounds ()
  "Return the start and end positions of the current cell."
  (save-excursion
    (let ((start (google-colab--cell-start)))
      (goto-char start)
      (forward-line 1)
      (cons start (or (google-colab--find-cell-marker) (point-max))))))

(defun google-colab--quoted-memo-end (limit)
  "Return the line end of a standalone triple-quoted note at point, before LIMIT."
  (when (looking-at "\"\"\"\\|'''")
    (let ((delimiter (match-string-no-properties 0)))
      (save-excursion
        (goto-char (match-end 0))
        (catch 'close
          (while (search-forward delimiter limit t)
            ;; A delimiter preceded by an odd number of backslashes is escaped.
            (let* ((start (- (point) (length delimiter)))
                   (backslashes (save-excursion (goto-char start) (skip-chars-backward "\\\\"))))
              (if (cl-evenp backslashes)
                  (throw 'close (when (looking-at-p "[ \t\r]*$") (line-end-position)))
                (goto-char (1+ start))))))))))

(defun google-colab--cell-note (bounds)
  "Return the opening quote and closing line end of the note at BOUNDS."
  (save-excursion
    (goto-char (car bounds))
    (when (looking-at-p google-colab--cell-marker)
      (forward-line 1)
      (skip-chars-forward " \t\n\r" (cdr bounds))
      (when-let ((end (and (< (point) (cdr bounds)) (google-colab--quoted-memo-end (cdr bounds)))))
        (cons (point) end)))))

(defun google-colab--section-heading (bounds)
  "Return the level, title and memo end for a section at BOUNDS."
  (save-excursion
    (goto-char (car bounds))
    (when (looking-at google-colab--section-heading-regexp)
      (let ((level (length (match-string 1)))
            (title (string-trim (match-string-no-properties 2)))
            (text-end (match-end 0)))
        (list level title (or (cdr (google-colab--cell-note bounds)) text-end))))))

(defun google-colab--text-cell-bounds ()
  "Return the bounds of the section heading cell at point, if any."
  (save-excursion
    (goto-char (google-colab--cell-start))
    (when (looking-at-p google-colab--section-heading-regexp)
      (let ((bounds (google-colab--cell-bounds)))
        (when (google-colab--section-heading bounds)
          bounds)))))

(defun google-colab--heading-at-point ()
  "Return the section heading position and level at point, or nil."
  (when (looking-at google-colab--section-heading-regexp)
    (cons (point) (- (match-end 1) (match-beginning 1)))))

(defun google-colab--heading-before (position)
  "Return the preceding section heading's position and level before POSITION."
  (let ((scope (list (buffer-chars-modified-tick) (point-min) (point-max))))
    (pcase google-colab--heading-cache
      ((and `(,cached-scope ,start ,end ,heading)
            (guard (and (equal cached-scope scope) (<= start position) (< position end))))
       heading)
      (_
       (save-excursion
         (save-match-data
           (goto-char position)
           (let* ((previous (google-colab--find-cell-marker t nil nil google-colab--section-heading-regexp))
                  (heading (when previous
                             (goto-char previous)
                             (google-colab--heading-at-point)))
                  (start (if previous (1+ previous) (point-min)))
                  (end (progn
                         (goto-char position)
                         (or (google-colab--find-cell-marker nil nil nil google-colab--section-heading-regexp)
                             (point-max)))))
             (setq google-colab--heading-cache (list scope start end heading))
             heading)))))))

(defun google-colab--title-match-data (level beg end title-beg title-end)
  "Return fontification matches for a LEVEL title from TITLE-BEG to TITLE-END.
BEG and END delimit the whole span."
  (pcase level
    (1 (list beg end title-beg title-end))
    (2 (list beg end nil nil title-beg title-end))
    ((or 3 4) (list beg end nil nil nil nil title-beg title-end))
    (_ (list beg end))))

(defun google-colab--note-region (note)
  "Return the contents of NOTE, excluding its quotes."
  (when note
    (save-excursion
      (goto-char (cdr note))
      (skip-chars-backward " \t\r")
      (cons (+ (car note) 3) (- (point) 3)))))

(defun google-colab--call-with-markdown-note (region function)
  "Call FUNCTION in a temporary Markdown buffer with the text from REGION."
  (let ((text (buffer-substring-no-properties (car region) (cdr region)))
        (directory (if buffer-file-name (file-name-directory buffer-file-name) default-directory)))
    (with-temp-buffer
      (setq default-directory directory)
      (insert text)
      (delay-mode-hooks (markdown-mode))
      (goto-char (point-min))
      (funcall function))))

(defun google-colab--style-note-heading (beg end level)
  "Apply the font size for Markdown heading LEVEL between BEG and END."
  (when (< beg end)
    (let ((height (aref [1.7 1.35 1.23 1.14 1.07 1.0] (1- level))))
      (font-lock-prepend-text-property beg end 'face (list :height height :weight 'bold)))))

(defun google-colab--remove-edited-note-image (overlay after &rest _)
  "Drop OVERLAY before an edit changes its image link."
  (unless after (delete-overlay overlay)))

(defun google-colab--note-image-overlay (start end)
  "Create an image overlay from START to END unless one already exists there."
  (unless (seq-some (lambda (overlay)
                     (and (overlay-get overlay 'google-colab-note-image) (= (overlay-start overlay) start)))
                   (overlays-at start))
    (let ((overlay (make-overlay start end nil t)))
      (overlay-put overlay 'google-colab-note-image t)
      (overlay-put overlay 'evaporate t)
      (overlay-put overlay 'modification-hooks '(google-colab--remove-edited-note-image))
      overlay)))

(defun google-colab--finish-note-image (status overlay)
  "Display the downloaded image on OVERLAY after a successful URL STATUS."
  (unwind-protect
      (when (and (not (plist-get status :error))
                 (overlay-buffer overlay)
                 (integerp url-http-response-status) (<= 200 url-http-response-status 299)
                 (and (boundp 'url-http-end-of-headers) url-http-end-of-headers))
        (let ((data (buffer-substring-no-properties (1+ url-http-end-of-headers) (point-max))))
          (when-let ((image (ignore-errors (create-image data nil t))))
            (overlay-put overlay 'display image))))
    (kill-buffer (current-buffer))))

(defun google-colab--load-note-image (url overlay)
  "Queue URL for OVERLAY if the image is still enabled."
  (when (overlay-buffer overlay)
    (with-current-buffer (overlay-buffer overlay)
      (require 'url-queue)
      (condition-case nil
          (url-queue-retrieve url #'google-colab--finish-note-image (list overlay) t t)
        (error nil)))))

(defun google-colab--display-markdown-note-images (source offset)
  "Copy images from the Markdown note to SOURCE, shifted by OFFSET."
  (save-excursion
    (goto-char (point-min))
    (when (search-forward "![" nil t)
      (let ((markdown-display-remote-images nil))
        (ignore-errors (markdown-display-inline-images)))
      (dolist (image markdown-inline-image-overlays)
        (let ((start (+ offset (overlay-start image)))
              (end (+ offset (overlay-end image)))
              (display (overlay-get image 'display)))
          (with-current-buffer source
            (when-let ((overlay (google-colab--note-image-overlay start end)))
              (overlay-put overlay 'display display)))))
      (goto-char (point-min))
      (while (re-search-forward markdown-regex-link-inline nil t)
        (when-let* (((match-beginning 1))
                    (url (match-string-no-properties 6))
                    ((string-prefix-p "https://" url t))
                    (start (match-beginning 0))
                    (end (match-end 0))
                    ((not (markdown-code-block-at-point-p start)))
                    ((not (markdown-inline-code-at-point-p start))))
          (with-current-buffer source
            (when-let ((overlay (google-colab--note-image-overlay (+ offset start) (+ offset end))))
              (run-at-time 0 nil #'google-colab--load-note-image url overlay))))))))

(defun google-colab--note-images-with-property-p (region property)
  "Return non-nil if an overlay in REGION has PROPERTY."
  (seq-some (lambda (overlay) (overlay-get overlay property)) (overlays-in (car region) (cdr region))))

(defun google-colab--open-note-link (&optional event)
  "Open the Markdown note link at point or under mouse EVENT."
  (interactive (list (and (mouse-event-p last-command-event) last-command-event)))
  (when event (posn-set-point (event-start event)))
  (if-let ((url (get-char-property (point) 'google-colab-note-url)))
      (browse-url url)
    (user-error "No web link at point")))

(defvar google-colab--note-link-map
  (let ((map (make-sparse-keymap)))
    (dolist (key '("RET" "<return>" "<mouse-2>"))
      (keymap-set map key #'google-colab--open-note-link))
    map)
  "Keymap for web links in Colab notes.")

(defun google-colab--clear-note-links (beg end)
  "Delete Colab note link overlays between BEG and END."
  (dolist (overlay (overlays-in beg end))
    (when (or (overlay-get overlay 'google-colab-note-url)
              (overlay-get overlay 'google-colab-note-link-markup))
      (delete-overlay overlay))))

;;;###autoload
(defun google-colab-toggle-note-link-markup ()
  "Show or hide the Markdown source of labeled links in this buffer."
  (interactive)
  (setq google-colab--note-link-markup-visible (not google-colab--note-link-markup-visible))
  (let ((invisible (unless google-colab--note-link-markup-visible 'google-colab-note-link-markup)))
    (save-restriction
      (widen)
      (dolist (overlay (overlays-in (point-min) (point-max)))
        (when (overlay-get overlay 'google-colab-note-link-markup)
          (overlay-put overlay 'invisible invisible)))))
  (when font-lock-mode (font-lock-flush))
  (force-window-update (current-buffer)))

(defun google-colab--hide-note-link-markup (start end)
  "Hide the Markdown link delimiters or destination between START and END."
  (unless (and (listp buffer-invisibility-spec)
               (memq 'google-colab-note-link-markup buffer-invisibility-spec))
    (add-to-invisibility-spec 'google-colab-note-link-markup))
  (let ((overlay (make-overlay start end nil t)))
    (overlay-put overlay 'google-colab-note-link-markup t)
    (unless google-colab--note-link-markup-visible
      (overlay-put overlay 'invisible 'google-colab-note-link-markup))
    (overlay-put overlay 'isearch-open-invisible #'delete-overlay)))

(defun google-colab--markdown-note-link-at-point ()
  "Return Markdown link data for a complete web link on the current line."
  (condition-case nil
      (save-restriction
        ;; An unfinished destination can otherwise match a parenthesis on a later line.
        (narrow-to-region (line-beginning-position) (line-end-position))
        (let* ((link (markdown-link-at-pos (point)))
               (start (nth 0 link))
               (stop (nth 1 link))
               (label (nth 2 link))
               (open (and start label (+ start (length label) 2))))
          (when (and start stop
                     (or (not (and open (eq (char-after open) ?\()))
                         (eql (scan-sexps open 1) stop)))
            link)))
    ((scan-error args-out-of-range wrong-type-argument) nil)))

(defun google-colab--font-lock-note-links (source offset beg end)
  "Copy web links from the Markdown buffer to SOURCE, shifted by OFFSET.
Update links that intersect BEG through END."
  (with-current-buffer source
    (google-colab--clear-note-links beg end))
  (save-excursion
    (goto-char (point-min))
    (while (< (point) (point-max))
      (let ((next (next-single-property-change (point) 'keymap nil (point-max))))
        (when-let* (((get-text-property (point) 'keymap))
                    (link (google-colab--markdown-note-link-at-point)))
          (pcase-let ((`(,start ,stop ,label ,url ,reference ,_ ,image) link))
            (when (and start stop (not image))
              (setq next (max next stop))
              (when-let* ((target (or url (and reference (markdown-link-url))))
                          ((or (string-prefix-p "https://" target t) (string-prefix-p "http://" target t)))
                          (from (+ offset start))
                          (to (+ offset stop))
                          ((and (< from end) (< beg to))))
                (with-current-buffer source
                  (let ((overlay (make-overlay from to nil t)))
                    (overlay-put overlay 'google-colab-note-url target)
                    (overlay-put overlay 'keymap google-colab--note-link-map)
                    (overlay-put overlay 'mouse-face 'highlight)
                    (overlay-put overlay 'follow-link t)
                    (overlay-put overlay 'help-echo target))
                  (when (and label (not (string-empty-p label)) (eq (char-after from) ?\[))
                    (google-colab--hide-note-link-markup from (1+ from))
                    (google-colab--hide-note-link-markup (+ from 1 (length label)) to)))))))
        (goto-char next)))))

(defun google-colab--note-table-separators (start end offset)
  "Return the source positions of the pipes in each Markdown row from START to END.
OFFSET maps positions in the Markdown buffer to the source buffer."
  (save-excursion
    (goto-char start)
    (let (rows)
      (while (< (point) end)
        (let ((line-end (line-end-position))
              pipes)
          (while (search-forward "|" line-end t)
            (let ((pipe (1- (point))))
              (unless (or (markdown-inline-code-at-point-p pipe)
                          (cl-oddp (save-excursion (goto-char pipe) (skip-chars-backward "\\\\"))))
                (push (+ offset pipe) pipes))))
          (when pipes (push (nreverse pipes) rows)))
        (forward-line 1))
      (nreverse rows))))

(defun google-colab--note-table-field-width (start end)
  "Measure the displayed text between START and END, excluding hidden link markup."
  (let (parts)
    (while (< start end)
      (let ((next (next-single-char-property-change start 'invisible nil end)))
        (unless (eq (get-char-property start 'invisible) 'google-colab-note-link-markup)
          (push (buffer-substring start next) parts))
        (setq start next)))
    (string-pixel-width (apply #'concat (nreverse parts)))))

(defun google-colab--align-note-table (rows)
  "Align the pipe separators in ROWS by pixel width."
  (let* ((widths (make-vector (apply #'max (mapcar #'length rows)) 0))
         (prefix (get-char-property (caar rows) 'line-prefix))
         (prefix-width (if (stringp prefix) (string-pixel-width prefix) 0))
         (space-width (string-pixel-width (propertize " " 'face 'markdown-table-face)))
         layouts)
    (dolist (row rows)
      (let ((start (save-excursion (goto-char (car row)) (line-beginning-position)))
            layout)
        (cl-loop for pipe in row for column from 0 do
                 (let* ((padding (if (zerop column) pipe
                                   (save-excursion
                                     (goto-char pipe)
                                     (skip-chars-backward " \t" start)
                                     (point))))
                        (width (+ (google-colab--note-table-field-width start padding)
                                  (if (< padding pipe) space-width 0))))
                   (aset widths column (max (aref widths column) width))
                   (push (cons padding pipe) layout))
                 (setq start pipe))
        (push (nreverse layout) layouts)))
    (dolist (row layouts)
      (let ((position prefix-width))
        (cl-loop for (padding . pipe) in row for column from 0 do
                 (cl-incf position (aref widths column))
                 (let* ((display (list 'space :align-to (list '+ 'left (list position))))
                        (overlay (make-overlay padding (if (< padding pipe) pipe (1+ pipe)) nil t)))
                   (overlay-put overlay 'google-colab-note-table t)
                   (overlay-put overlay 'evaporate t)
                   (if (< padding pipe)
                       (overlay-put overlay 'display display)
                     (overlay-put overlay 'before-string (propertize " " 'display display)))))))))

(defun google-colab--font-lock-note-tables (source offset beg end)
  "Align Markdown tables intersecting BEG through END in SOURCE.
OFFSET maps positions in the Markdown buffer to SOURCE."
  (save-excursion
    (goto-char (point-min))
    (while (re-search-forward "^[ \t]*|[ \t]*:?-[-| :\t]*$" nil t)
      (when (markdown-table-at-point-p)
        (let* ((divider (line-beginning-position))
               (start (markdown-table-begin))
               (stop (markdown-table-end)))
          (when (and (< start divider) (< (+ offset start) end) (< beg (+ offset stop)))
            (when-let ((rows (google-colab--note-table-separators start stop offset)))
              (with-current-buffer source
                (remove-overlays (+ offset start) (+ offset stop) 'google-colab-note-table t)
                (google-colab--align-note-table rows))))
          (goto-char stop))))))

(defun google-colab--font-lock-markdown-note (region beg end)
  "Apply Markdown faces and links from REGION between BEG and END."
  (let ((source (current-buffer))
        (offset (1- (car region)))
        (show-images (and google-colab-show-note-images (display-images-p)
                          (not (google-colab--note-images-with-property-p region 'google-colab-note-images-hidden)))))
    (google-colab--call-with-markdown-note
     region
     (lambda ()
       (font-lock-ensure)
       (google-colab--font-lock-note-links source offset beg end)
       (let ((pos (point-min))
             (limit (min (point-max) (- end offset))))
         (while (< pos limit)
           (let ((next (next-single-property-change pos 'face nil limit))
                 (face (get-text-property pos 'face)))
             (when (and face (< beg (+ offset next)))
               (with-current-buffer source
                 (font-lock-prepend-text-property (max beg (+ offset pos)) (+ offset next) 'face face)))
             (setq pos next))))
       (while (< (point) (point-max))
         (when (markdown-heading-at-point (point))
           (let ((level (markdown-outline-level))
                 (start (+ offset (match-beginning 0)))
                 (stop (+ offset (match-end 0))))
             (when (and level (<= 1 level 6))
               (with-current-buffer source
                 (google-colab--style-note-heading (max beg start) (min end stop) level)))))
         (goto-char (next-single-property-change (point) 'markdown-heading nil (point-max))))
       (when (display-graphic-p)
         (google-colab--font-lock-note-tables source offset beg end))
       (when show-images
         (google-colab--display-markdown-note-images source offset))))))

(defun google-colab--font-lock-note (note beg end)
  "Style the Markdown NOTE between BEG and END."
  (if (require 'markdown-mode nil t)
      (google-colab--font-lock-markdown-note (google-colab--note-region note) beg end)
    (google-colab--font-lock-note-atx-headings (car note) beg end)))

(defun google-colab--font-lock-note-atx-headings (start beg end)
  "Style hash headings from START between BEG and END when Markdown mode is absent."
  (save-excursion
    (goto-char (+ start 3))
    (forward-line 1)
    (let (fence)
      (while (and (< (point) end)
                  (re-search-forward "^ \\{0,3\\}\\(`\\{3,\\}\\|~\\{3,\\}\\|#\\{1,6\\}\\)\\(.*\\)$" end t))
        (let* ((marker (match-string-no-properties 1))
               (rest (match-string-no-properties 2))
               (kind (aref marker 0)))
          (cond
           ((eq kind ?#)
            (when (and (not fence) (< beg (point)) (string-match-p "\\`[ \t]+[^ \t]" rest))
              (google-colab--style-note-heading (max beg (match-beginning 1)) (point) (length marker))))
           ((not fence) (setq fence marker))
           ((and (eq kind (aref fence 0)) (>= (length marker) (length fence)) (string-blank-p rest))
            (setq fence nil))))))))

(defun google-colab--font-lock-text-cell (limit)
  "Match the next cell note up to LIMIT."
  (catch 'memo
    (while (< (point) limit)
      (let* ((bounds (google-colab--cell-bounds))
             (note (google-colab--cell-note bounds)))
        (when note
          (let* ((body-start (save-excursion (goto-char (car bounds)) (line-beginning-position 2)))
                 (beg (max (point) body-start))
                 (end (min limit (cdr bounds) (1+ (cdr note)))))
            (when (< beg end)
              (font-lock-prepend-text-property beg end 'face 'google-colab-text-cell-face)
              (google-colab--font-lock-note note beg end)
              (put-text-property (car bounds) end 'font-lock-multiline t)
              (goto-char end)
              (set-match-data (list beg end))
              (throw 'memo t))))
        (goto-char (min limit (cdr bounds)))))))

(defun google-colab--separator-face (state)
  "Return the separator face for cell execution STATE."
  (pcase state
    ('running 'google-colab-cell-running-face)
    ('success 'google-colab-cell-succeeded-face)
    ('failed 'google-colab-cell-failed-face)
    ('interrupted 'google-colab-cell-interrupted-face)
    (_ 'google-colab-cell-separator-face)))

(defun google-colab--status-overlay-at (start)
  "Return the Colab status overlay at START, if present."
  (seq-find (lambda (overlay) (overlay-get overlay 'google-colab-cell-status)) (overlays-at start)))

(defun google-colab--display-cell-state (overlay)
  "Return the cell's own state on OVERLAY, including active section runs."
  (or (and (overlay-get overlay 'google-colab-section-running) 'running)
      (overlay-get overlay 'google-colab-cell-state)))

(defun google-colab--cell-state-at (start)
  "Return the visible execution state of the cell at START."
  (when-let ((badge (google-colab--status-overlay-at start)))
    (google-colab--display-cell-state badge)))

(defun google-colab--cell-code-start (bounds &optional heading)
  "Return the first position after any separator and note at BOUNDS.
Use parsed section HEADING when available."
  (save-excursion
    (if-let ((note-end (if heading (nth 2 heading) (cdr (google-colab--cell-note bounds)))))
        (google-colab--memo-boundary note-end)
      (goto-char (car bounds))
      (when (looking-at-p google-colab--cell-marker)
        (forward-line 1))
      (point))))

(defun google-colab--cell-executable-p (bounds heading)
  "Return non-nil for a nonempty code cell or a HEADING with code at BOUNDS."
  (save-excursion
    (goto-char (google-colab--cell-code-start bounds heading))
    (skip-chars-forward " \t\n\r\f\v" (cdr bounds))
    (< (point) (cdr bounds))))

(defun google-colab--separator-face-at (start)
  "Return the separator face for the cell at START."
  (google-colab--separator-face (google-colab--cell-state-at start)))

(defconst google-colab--cell-keywords
  '((google-colab--font-lock-separator
     (0 (google-colab--separator-face-at (match-beginning 0)) prepend)
     (1 'google-colab-top-level-text-cell-face prepend t)
     (2 'google-colab-subsection-text-cell-face prepend t)
     (3 'google-colab-deep-section-title-face prepend t))
    (google-colab--font-lock-text-cell
     (0 nil))))

(defun google-colab--memo-boundary (memo-end)
  "Return the first position after the line ending at MEMO-END."
  (save-excursion
    (goto-char memo-end)
    (line-beginning-position 2)))

(defun google-colab--section-layout-in-change (beg end)
  "Return the last cell end and heading layouts touched by BEG to END."
  (save-excursion
    (goto-char (max (point-min) (1- beg)))
    (let ((bounds (google-colab--cell-bounds))
          cell-end layout)
      (while bounds
        (setq cell-end (cdr bounds))
        (let* ((heading (google-colab--section-heading bounds))
               (note-end (if heading (nth 2 heading) (cdr (google-colab--cell-note bounds)))))
          (when note-end
            (push (list (car bounds) (car heading) (google-colab--memo-boundary note-end)) layout)))
        (setq bounds (when (and (<= cell-end end) (< cell-end (point-max)))
                       (goto-char cell-end)
                       (google-colab--cell-bounds))))
      (cons cell-end layout))))

(defun google-colab--remember-section-levels (beg end)
  "Record the section layout affected by an edit between BEG and END."
  (save-match-data
    (setq google-colab--section-levels-before-change (google-colab--section-layout-in-change beg end))))

(defun google-colab--changed-memo-range (before after beg end old-end)
  "Return the heading and memo range touched by the edit from BEG to END.
BEFORE and AFTER are the layouts on either side of the edit.  OLD-END
is its end before the change."
  (let ((start end)
        (stop beg)
        (delta (- end old-end)))
    ;; Include text that lost its memo face when the memo became shorter.
    (pcase-dolist (`(,heading ,_ ,memo-end) before)
      (when (and (<= heading old-end) (< beg memo-end))
        (setq start (min start heading beg)
              stop (max stop end (+ memo-end delta)))))
    (pcase-dolist (`(,heading ,_ ,memo-end) after)
      (when (and (<= heading end) (< beg memo-end))
        (setq start (min start heading)
              stop (max stop memo-end))))
    (when (< start stop)
      (cons start stop))))

(defun google-colab--discard-invalid-cell-overlays (beg end)
  "Discard badges, folds and outputs with invalid anchors near BEG through END."
  (save-excursion
    (goto-char beg)
    (let ((start (line-beginning-position))
          (stop (progn (goto-char end) (line-beginning-position 2))))
      (dolist (overlay (overlays-in start stop))
        (when-let* ((position (overlay-start overlay))
                    ((<= start position)))
          (let* ((kind (overlay-get overlay 'invisible))
                 (fold (memq kind '(google-colab-code-cell google-colab-section)))
                 (preview (overlay-get overlay 'google-colab-preview-folds)))
            (when (overlay-get overlay 'google-colab-output)
              (goto-char position)
              (if (or (eolp) (and (bolp) (looking-at-p google-colab--cell-marker)))
                  (unless (eq (overlay-get overlay 'google-colab-output-at-end) (eobp))
                    (google-colab--set-output-at-end overlay (eobp))
                    (google-colab--refresh-output-visibility overlay))
                (delete-overlay overlay)))
            (when (or fold preview (overlay-get overlay 'google-colab-cell-status))
              (goto-char position)
              (let ((at-end (eolp)))
                (when fold (beginning-of-line))
                (unless (and (or (not fold) at-end)
                             (looking-at-p (if (or preview (eq kind 'google-colab-section))
                                               google-colab--section-heading-regexp
                                             google-colab--cell-marker))
                             (not (nth 3 (syntax-ppss))))
                  (cond (fold (google-colab--unfold-section overlay))
                        (preview (google-colab--discard-section-preview overlay))
                        (t (delete-overlay overlay))))))))))))

(defun google-colab--refontify-text-cell (beg end old-length)
  "Refresh text cells near the edit between BEG and END."
  (when (and (zerop old-length) (< beg end))
    (google-colab--keep-output-above-inserted-lines beg end))
  (when (and undo-in-progress
             (save-excursion
               (goto-char beg)
               (and (bolp) (or (eobp) (looking-at-p google-colab--cell-marker)))))
    (google-colab--refresh-preview-at beg end))
  (save-match-data
    (let* ((old-layout google-colab--section-levels-before-change)
           (layout (google-colab--section-layout-in-change beg end))
           (before (cdr old-layout))
           (after (cdr layout))
           (sections-before (seq-filter #'cadr before))
           (sections-after (seq-filter #'cadr after))
           (old-end (+ beg old-length))
           (old-cell-end (when (car old-layout) (+ (car old-layout) (- end old-end))))
           (cell-end (car layout))
           (boundaries-changed (and old-cell-end (/= old-cell-end cell-end)))
           (affected-end (if boundaries-changed (max cell-end old-cell-end) end))
           (levels-changed (or (/= (length sections-before) (length sections-after))
                               (cl-some (lambda (old new)
                                          (or (/= (car old) (car new)) (/= (cadr old) (cadr new))))
                                        sections-before sections-after))))
      (google-colab--discard-invalid-cell-overlays beg affected-end)
      (when (or levels-changed boundaries-changed (/= (length before) (length after))
                (cl-some (lambda (old new)
                           (let* ((boundary (nth 2 old))
                                  (expected (cond ((<= boundary beg) boundary)
                                                  ((>= boundary old-end) (+ boundary (- end old-end)))
                                                  (t beg))))
                             (/= expected (nth 2 new))))
                         before after))
        (when-let ((range (google-colab--changed-memo-range before after beg end old-end)))
          (remove-overlays (car range) (cdr range) 'google-colab-note-image t))
        (google-colab--refresh-section-guides))
      (when levels-changed
        (save-excursion
          (goto-char beg)
          (let* ((marker (line-beginning-position))
                 (old (assq marker before))
                 (new (assq marker after)))
            (when (and old (< marker beg) (<= end (line-end-position))
                       (not (eql (cadr old) (cadr new))))
              (when-let ((fold (google-colab--section-fold-at marker)))
                (google-colab--unfold-section fold))
              (when-let ((preview (google-colab--section-preview-at marker)))
                (google-colab--discard-section-preview preview))))))
      (when font-lock-mode
        (let ((range (google-colab--changed-memo-range before after beg end old-end)))
          (when range
            (google-colab--clear-note-links (car range) (cdr range))
            (remove-overlays (car range) (cdr range) 'google-colab-note-table t))
          (cond (levels-changed (font-lock-flush (if range (min beg (car range)) beg) (point-max)))
                (boundaries-changed
                 (font-lock-flush (if range (min beg (car range)) beg)
                                  (if range (max affected-end (cdr range)) affected-end)))
                (range (font-lock-flush (car range) (cdr range)))))))))

(defun google-colab--sections (&optional include-code-cells)
  "Return section entries in buffer order, with each cell's start position.
With INCLUDE-CODE-CELLS, also include titled code cells with nil level.
The value `all' includes unnamed code cells too."
  (save-excursion
    (goto-char (point-min))
    (let (sections)
      (while (< (point) (point-max))
        (let* ((bounds (google-colab--cell-bounds))
               (heading (google-colab--section-heading bounds)))
          (cond
           (heading (push (cons (car bounds) heading) sections))
           ((and include-code-cells (looking-at google-colab--cell-marker))
            (if (eq include-code-cells 'all)
                (push (list (car bounds) nil nil nil) sections)
              (let ((title (string-trim (buffer-substring-no-properties (match-end 0) (line-end-position)))))
                (unless (string-empty-p title)
                  (push (list (car bounds) nil title nil) sections))))))
          (goto-char (cdr bounds))))
      (nreverse sections))))

(defun google-colab--section-index ()
  "Return an Imenu index of sections and named cells in outline order."
  (let ((used (make-hash-table :test 'equal))
        (cell-start (google-colab--cell-start))
        parents entries current)
    (dolist (section (google-colab--sections t))
      (pcase-let ((`(,start ,level ,title . ,_) section))
        (when level
          (while (and parents (>= (car parents) level))
            (pop parents)))
        (let* ((depth (if level (1- level) (or (car parents) 0)))
               (label (concat (make-string (* 2 depth) ?\s) title))
               (name label))
          (while (gethash name used)
            (setq name (format "%s [%d]" label (cl-incf (gethash label used)))))
          (puthash name 1 used)
          (push (cons name (copy-marker start)) entries))
        (when level
          (push level parents))
        (when (or (= start cell-start) (and level (< start cell-start)))
          (setq current (caar entries)))))
    (when current
      (put-text-property 0 (length current) 'google-colab-imenu-current-section t current))
    (nreverse entries)))

(defun google-colab--goto-section (name position)
  "Jump to the Imenu entry NAME at POSITION and reveal its heading."
  (imenu-default-goto-function name position)
  (dolist (overlay (overlays-at (point)))
    (when (memq (overlay-get overlay 'invisible) '(google-colab-section google-colab-code-cell))
      (google-colab--unfold-section overlay))))

(defun google-colab-imenu-section ()
  "Select a Colab section or named code cell and jump to it.
Start with the named cell or section at point selected.
In an unnamed code cell, select its containing section.
Use the interface specified by `google-colab-section-picker'."
  (interactive)
  (let* ((index (google-colab--section-index))
         (current (car (seq-find (lambda (entry)
                                   (get-text-property 0 'google-colab-imenu-current-section (car entry)))
                                 index)))
         (prompt "Colab section or cell"))
    (unless index (user-error "No Colab sections or named cells in this buffer"))
    (when-let* ((choice (if (and (eq google-colab-section-picker 'helm) (require 'helm-mode nil t))
                            (helm-comp-read (concat prompt ": ") (mapcar #'car index)
                                            :must-match t :nomark t :name "Colab sections and cells"
                                            :preselect (when current (concat "^" (regexp-quote current) "$"))
                                            :buffer "*helm Colab sections*")
                          (let ((completions-sort nil)
                                (completion-extra-properties '(:category imenu))
                                (default (when current (substring-no-properties current))))
                            (completing-read (format-prompt prompt default) index nil t
                                             nil 'google-colab--imenu-history default))))
                (entry (assoc choice index)))
      (imenu (list (car entry) (cdr entry) #'google-colab--goto-section)))))

(defun google-colab--navigate-same-level (backward)
  "Go to the next visible cell at the same level, or BACKWARD if non-nil."
  (let ((start (google-colab--cell-start))
        (cells (google-colab--sections 'all))
        (section-level 0)
        previous)
    (dolist (cell cells)
      (if (nth 1 cell)
          (setq section-level (nth 1 cell))
        (setf (nth 1 cell) (1+ section-level))))
    (while (and cells (< (caar cells) start))
      (push (pop cells) previous))
    (when (eql start (caar cells))
      (let* ((level (nth 1 (pop cells)))
             (target (seq-find (lambda (cell)
                                 (or (< (nth 1 cell) level)
                                     (and (= (nth 1 cell) level) (not (invisible-p (car cell))))))
                               (if backward previous cells))))
        (when (and target (= (nth 1 target) level))
          (goto-char (car target)))))))

(defun google-colab-up-section ()
  "Go to the enclosing section from a code cell, or to a section's parent."
  (interactive)
  (let* ((start (google-colab--cell-start))
         (previous (nreverse (seq-take-while (lambda (section) (<= (car section) start))
                                           (google-colab--sections))))
         (current (car previous))
         (target (if (eql start (car current))
                     (seq-find (lambda (section) (< (nth 1 section) (nth 1 current))) (cdr previous))
                   current)))
    (unless target
      (user-error "No parent Colab section"))
    (google-colab--goto-section (nth 2 target) (car target))))

(defun google-colab-up-element ()
  "Go to the current cell's separator, or up a section from the separator."
  (interactive)
  (let ((start (google-colab--cell-start)))
    (unless (save-excursion (goto-char start) (looking-at-p google-colab--cell-marker))
      (user-error "No Colab cell separator at point"))
    (if (= (line-beginning-position) start)
        (google-colab-up-section)
      (google-colab--goto-section nil start))))

(defun google-colab-next-sibling-section ()
  "Go to the next visible cell or heading at the same level."
  (interactive)
  (google-colab--navigate-same-level nil))

(defun google-colab-previous-sibling-section ()
  "Go to the previous visible cell or heading at the same level."
  (interactive)
  (google-colab--navigate-same-level t))

(defun google-colab--open-section-on-edit (overlay after &rest _)
  "Remove the fold covered by OVERLAY before editing its text."
  (unless (or after google-colab--changing-section-levels)
    (if (overlay-get overlay 'google-colab-preview-folds)
        (google-colab--discard-section-preview overlay)
      (google-colab--unfold-section overlay))))

(defun google-colab--unfold-section (overlay)
  "Remove fold OVERLAY and restore any visible cell outputs."
  (when-let ((buffer (overlay-buffer overlay)))
    (with-current-buffer buffer
      (let ((start (overlay-start overlay))
            (end (overlay-end overlay)))
        (delete-overlay overlay)
        (google-colab--refresh-output-range start end)))))

(defun google-colab--fold-region (start end kind)
  "Hide text from START to END using fold category KIND."
  (when (< start end)
    (add-to-invisibility-spec (cons kind t))
    (let ((overlay (make-overlay start end)))
      (overlay-put overlay 'invisible kind)
      (overlay-put overlay 'modification-hooks '(google-colab--open-section-on-edit))
      (overlay-put overlay 'insert-in-front-hooks '(google-colab--open-section-on-edit))
      (overlay-put overlay 'isearch-open-invisible #'google-colab--unfold-section)
      (google-colab--refresh-output-range start end)
      overlay)))

(defun google-colab--discard-section-preview (overlay)
  "Remove the preview at OVERLAY and unfold the cells it hid."
  (let ((folds (cdr (overlay-get overlay 'google-colab-preview-folds))))
    (delete-overlay overlay)
    (mapc #'google-colab--unfold-section folds)))

(defun google-colab--section-preview-at (start)
  "Return the preview overlay on the section marker at START."
  (seq-find (lambda (overlay) (overlay-get overlay 'google-colab-preview-folds))
            (overlays-at start)))

(defun google-colab--separator-end (marker)
  "Return the end of the separator line at MARKER."
  (save-excursion
    (goto-char marker)
    (line-end-position)))

(defun google-colab--fold-section (marker section-end)
  "Fold the section at MARKER up to SECTION-END, leaving the next heading visible."
  (let ((end (if (< section-end (point-max)) (1- section-end) section-end)))
    (dolist (overlay (overlays-in marker end))
      (when (overlay-get overlay 'google-colab-preview-folds)
        (google-colab--discard-section-preview overlay)))
    (google-colab--fold-region (google-colab--separator-end marker) end 'google-colab-section)))

(defun google-colab--section-fold-at (marker)
  "Return the fold for the section at MARKER, if any."
  (let ((end (google-colab--separator-end marker)))
    (seq-find (lambda (overlay)
                (and (= end (overlay-start overlay))
                     (eq (overlay-get overlay 'invisible) 'google-colab-section)))
              (overlays-at end))))

(defun google-colab--cell-body-folds-at (marker)
  "Return the folds hiding the body of the cell at MARKER."
  (let ((end (google-colab--separator-end marker)))
    (seq-filter (lambda (overlay)
                  (and (= end (overlay-start overlay))
                       (eq (overlay-get overlay 'invisible) 'google-colab-code-cell)))
                (overlays-at end))))

(defun google-colab--fold-cell-body (bounds)
  "Fold the body at BOUNDS, leaving the separator visible."
  (let ((end (cdr bounds)))
    (google-colab--fold-region (google-colab--separator-end (car bounds))
                               (if (< end (point-max)) (1- end) end) 'google-colab-code-cell)))

(defun google-colab--add-section-guide (start end depth)
  "Add a guide from START to END at outline DEPTH."
  (when (and (> depth 0) (or (< start end) (= start end (point-max))))
    (let ((guide (make-overlay start end nil nil t)))
      (overlay-put guide 'line-prefix
                   (propertize (apply #'concat (make-list depth "│ ")) 'face 'google-colab-preview-guide-face))
      ;; Let the deeper guide win even when a shorter guide is nested inside it.
      (overlay-put guide 'priority depth)
      (push guide google-colab--section-guides))))

(defun google-colab--clear-section-guides ()
  "Remove the buffer's nesting guides."
  (mapc #'delete-overlay google-colab--section-guides)
  (setq google-colab--section-guides nil))

(defun google-colab--refresh-section-guides ()
  "Rebuild nesting guides from the buffer's heading structure."
  (save-match-data
    (save-restriction
      (widen)
      (google-colab--clear-section-guides)
      (let ((start (point-min))
            (depth 0))
        (pcase-dolist (`(,marker ,level ,_ ,memo-end . ,_) (google-colab--sections))
          (let ((title-depth (1- level))
                (body-start (google-colab--memo-boundary memo-end)))
            (when (/= depth title-depth)
              (google-colab--add-section-guide start marker depth)
              (setq start marker))
            (google-colab--add-section-guide start body-start title-depth)
            (setq start body-start
                  depth level)))
        (google-colab--add-section-guide start (point-max) depth))
      (when-let* (((memq #'google-colab--resize-output window-size-change-functions))
                  (window (get-buffer-window (current-buffer) t)))
        (google-colab--resize-output window)))))

(defun google-colab--open-folds-in-range (start end)
  "Open folds and previews that start between START and END."
  (dolist (overlay (overlays-in start end))
    (when-let* ((position (overlay-start overlay))
                ((<= start position))
                ((< position end)))
      (cond
       ((overlay-get overlay 'google-colab-preview-folds)
        (google-colab--discard-section-preview overlay))
       ((memq (overlay-get overlay 'invisible) '(google-colab-section google-colab-code-cell))
        (google-colab--unfold-section overlay))))))

(defun google-colab--preview-section (start end &optional keep-preview)
  "Show only separators and titles from START to END.
With KEEP-PREVIEW, record the preview even if there are no bodies to hide."
  (save-excursion
    (let (folds)
      (google-colab--open-folds-in-range start end)
      (goto-char start)
      (while (< (point) end)
        (let ((bounds (google-colab--cell-bounds)))
          (when-let ((body-fold (google-colab--fold-cell-body bounds)))
            (push body-fold folds))
          (goto-char (cdr bounds))))
      (when (or folds keep-preview)
        (goto-char start)
        (let ((preview (make-overlay start (line-end-position) nil t nil)))
          (overlay-put preview 'google-colab-preview-folds (cons t folds))
          (overlay-put preview 'evaporate t)
          (overlay-put preview 'modification-hooks '(google-colab--open-section-on-edit)))))))

(defun google-colab--section-end (bounds &optional level)
  "Return the end of the section at BOUNDS.
Use LEVEL if supplied, or return nil if BOUNDS has no section heading."
  (when-let ((level (or level (car (google-colab--section-heading bounds)))))
    (save-excursion
      (goto-char (cdr bounds))
      (while (and (not (eobp))
                  (let* ((cell (google-colab--cell-bounds))
                         (heading (google-colab--section-heading cell)))
                    (unless (and heading (<= (car heading) level))
                      (goto-char (cdr cell))))))
      (point))))

(defun google-colab--refresh-preview-at (position &optional restored-end)
  "Refresh previews at POSITION and refold cells through RESTORED-END.
Each restored fold belongs to its nearest preview."
  (save-match-data
    (save-restriction
      (widen)
      (save-excursion
        (let ((pending position)
              (previews (seq-filter (lambda (overlay) (overlay-get overlay 'google-colab-preview-folds))
                                    (overlays-in (point-min) position))))
          (dolist (overlay (cl-sort previews #'> :key #'overlay-start))
            (when-let* ((start (overlay-start overlay))
                        ((< start position))
                        (bounds (progn (goto-char start) (google-colab--cell-bounds)))
                        (heading (google-colab--section-heading bounds))
                        (end (google-colab--section-end bounds (car heading)))
                        ((<= position end)))
              (let ((folds (seq-filter #'overlay-buffer (cdr (overlay-get overlay 'google-colab-preview-folds)))))
                (goto-char pending)
                (while (and restored-end (< (point) (min restored-end end)))
                  (let ((cell (google-colab--cell-bounds)))
                    (unless (google-colab--cell-body-folds-at (car cell))
                      (when-let ((fold (google-colab--fold-cell-body cell)))
                        (push fold folds)))
                    (goto-char (cdr cell))))
                (setq pending (point))
                (overlay-put overlay 'google-colab-preview-folds (cons t folds))))))))))

(defun google-colab--cycle-section (bounds)
  "Cycle the section at BOUNDS, previewing it only if it has child cells."
  (let* ((start (car bounds))
         (preview (google-colab--section-preview-at start))
         (fold (google-colab--section-fold-at start)))
    (cond (preview
           (google-colab--open-folds-in-range start (google-colab--section-end bounds
                                                                               (car (google-colab--section-heading bounds)))))
          (fold
           (let ((end (min (point-max) (1+ (overlay-end fold)))))
             (if (< (cdr bounds) end)
                 (google-colab--preview-section start end t)
               (google-colab--open-folds-in-range start end))))
          ((google-colab--open-inherited-preview bounds))
          (t (google-colab--fold-section start (google-colab--section-end bounds))))))

(defun google-colab--open-inherited-preview (bounds)
  "Open the subsection at BOUNDS if its parent is previewing its bodies."
  (let ((start (car bounds)))
    (when (google-colab--inside-section-preview-p start)
      (let ((end (google-colab--section-end bounds (car (google-colab--section-heading bounds)))))
        (when (seq-some (lambda (overlay)
                          (eq (overlay-get overlay 'invisible) 'google-colab-code-cell))
                        (overlays-in (google-colab--separator-end start) end))
          (google-colab--open-folds-in-range start end)
          t)))))

(defun google-colab-toggle-section ()
  "Cycle the focused section or toggle a code cell fold, keeping point in place."
  (interactive)
  (save-excursion
    (if-let ((bounds (google-colab--text-cell-bounds)))
        (google-colab--cycle-section bounds)
      (let* ((bounds (google-colab--cell-bounds))
             (folds (google-colab--cell-body-folds-at (car bounds))))
        (if folds
            (mapc #'google-colab--unfold-section folds)
          (google-colab--fold-cell-body bounds))))))

(defun google-colab--toggle-all-code-cells (&optional end fold-only)
  "Fold marked code cells before END, or unfold them if already folded.
With FOLD-ONLY, leave already folded cells folded."
  (let ((limit (or end (point-max)))
        open folded)
    (save-excursion
      (goto-char (point-min))
      (when-let ((first (or (google-colab--find-cell-marker nil limit)
                            (unless end (user-error "No Colab cell markers in this buffer")))))
        (goto-char first)
        (while (< (point) limit)
          (let ((bounds (google-colab--cell-bounds))
                (folds (google-colab--cell-body-folds-at (point))))
            (cond (folds (setq folded (nconc folds folded)))
                  ((< (line-beginning-position 2) (cdr bounds)) (push bounds open)))
            (goto-char (cdr bounds))))))
    (if (or open fold-only)
        (dolist (bounds open)
          (when-let ((fold (google-colab--fold-cell-body bounds)))
            (when (and (<= (overlay-start fold) (point)) (< (point) (overlay-end fold)))
              (goto-char (car bounds)))))
      (mapc #'google-colab--unfold-section folded))))

(defun google-colab--cycle-all-sections (sections)
  "Cycle SECTIONS and the standalone cells before the first section."
  (let ((first-section (caar sections))
        roots)
    (while sections
      (pcase-let ((`(,marker ,level . ,_) (pop sections)))
        (while (and sections (> (nth 1 (car sections)) level))
          (pop sections))
        (let* ((next (car sections))
               (end (or (car next) (point-max))))
          (when (< (google-colab--separator-end marker) (if next (1- end) end))
            (push (list marker next (google-colab--section-fold-at marker)
                        (google-colab--section-preview-at marker)
                        (save-excursion
                          (goto-char marker)
                          (< (cdr (google-colab--cell-bounds)) end)))
                  roots)))))
    (setq roots (nreverse roots))
    (cond
     ((null roots)
      (google-colab--toggle-all-code-cells first-section))
     ((and (seq-some (lambda (root) (nth 4 root)) roots)
           (seq-every-p (lambda (root) (nth 2 root)) roots))
      (google-colab--toggle-all-code-cells first-section t)
      (dolist (root roots)
        (when (nth 4 root)
          (google-colab--preview-section (car root) (or (car (nth 1 root)) (point-max)) t))))
     ((seq-every-p (lambda (root) (if (nth 4 root) (nth 3 root) (nth 2 root))) roots)
      (google-colab--open-folds-in-range (point-min) (point-max)))
     (t
      (google-colab--toggle-all-code-cells first-section t)
      (dolist (root roots)
        (pcase-let ((`(,marker ,next ,fold . ,_) root))
          (unless fold
            (when-let ((new-fold (google-colab--fold-section marker (or (car next) (point-max)))))
              (when (and (<= (overlay-start new-fold) (point)) (< (point) (overlay-end new-fold)))
                (goto-char marker))))))))))

(defun google-colab-toggle-all-sections ()
  "Cycle folding for all Colab sections and standalone marked cells."
  (interactive)
  (if-let ((sections (google-colab--sections)))
      (google-colab--cycle-all-sections sections)
    (google-colab--toggle-all-code-cells)))

(defun google-colab-next-cell ()
  "Move to the next Python cell marker outside folded Colab sections."
  (interactive)
  (goto-char (or (save-excursion
                   (end-of-line)
                   (google-colab--find-cell-marker nil nil t))
                 (user-error "No next Colab cell"))))

(defun google-colab-previous-cell ()
  "Move to the previous Python cell outside folded Colab sections."
  (interactive)
  (goto-char (or (save-excursion
                   (goto-char (google-colab--cell-start))
                   (or (google-colab--find-cell-marker t nil t)
                       (unless (or (bobp)
                                   (string-blank-p (buffer-substring-no-properties (point-min) (point))))
                         (point-min))))
                 (user-error "No previous Colab cell"))))

(defun google-colab--transpose-cells (start middle end &optional keep-folds)
  "Swap adjacent blocks at START and MIDDLE, ending at END.
When KEEP-FOLDS is non-nil, preserve folds and previews in the moved blocks."
  ;; Leave the separator and any final newline in place.
  (let* ((right-end (if (eq (char-before end) ?\n) (1- end) end))
         (new-middle (+ start (- right-end middle) 1))
         (buffer-end (save-restriction (widen) (point-max)))
         (new-position (lambda (position)
                         (+ position (if (< position middle) (- new-middle start) (- start middle)))))
         (cursor (funcall new-position (min (point) right-end)))
         (process (google-colab--execution))
         (location (and process (process-get process 'google-colab-location)))
         (pending (and location (eq (marker-buffer location) (current-buffer)) (marker-position location)))
         results outputs)
    (dolist (overlay (overlays-in start end))
      (let ((from (overlay-start overlay))
            (to (overlay-end overlay)))
        (cond
         ((overlay-get overlay 'google-colab-cell-status)
          (push (list overlay (funcall new-position from) (funcall new-position to)) results))
         ((seq-some (lambda (property) (overlay-get overlay property)) google-colab--output-properties)
          ;; A result anchored on a separator belongs to the preceding cell.
          (let ((position (cond ((= from start) start)
                                ((= from middle) right-end)
                                ((>= from right-end) (1- new-middle))
                                (t (funcall new-position from)))))
            (push (list overlay position (+ position (- to from))) outputs)))
         ((and keep-folds (overlay-get overlay 'google-colab-preview-folds))
          (push (list overlay (funcall new-position from) (funcall new-position to)) results))
         ((and (or (eq (overlay-get overlay 'invisible) 'google-colab-code-cell)
                   (and keep-folds (eq (overlay-get overlay 'invisible) 'google-colab-section)))
               (<= start from) (<= to end))
          ;; Leave the newline before the next heading visible.
          (let ((new-end (cond ((and (< from middle) (= to (1- middle)))
                                (if (= end buffer-end) end (1- end)))
                               ((and (>= from middle) (>= to right-end)) (1- new-middle))
                               (t (funcall new-position to)))))
            (push (list overlay (funcall new-position from) new-end) results))))))
    (atomic-change-group
      (unless (eq buffer-undo-list t)
        (push (list 'apply #'google-colab--remove-cell-display start end) buffer-undo-list))
      (transpose-regions start (1- middle) middle right-end))
    (dolist (result results)
      (apply #'move-overlay result))
    (dolist (output outputs)
      (apply #'move-overlay output)
      (when (overlay-get (car output) 'google-colab-output)
        (google-colab--set-output-at-end (car output) (= (nth 1 output) buffer-end))))
    (when google-colab-mode
      (google-colab--refresh-section-guides))
    (google-colab--refresh-output-range start end)
    (when (and pending (<= start pending end))
      (set-marker location (cond ((= pending start) start)
                                 ((= pending middle) end)
                                 ((= pending end) new-middle)
                                 (t (funcall new-position pending)))))
    (goto-char cursor)))

(defun google-colab--move-cell (backward)
  "Move marked code cells within their section, BACKWARD if non-nil."
  (let* ((selected (and (use-region-p) (< (region-beginning) (region-end))))
         (point-after-mark (and selected (> (point) (mark))))
         (start (if selected
                    (save-excursion (goto-char (region-beginning)) (google-colab--cell-start))
                  (google-colab--cell-start)))
         (end (save-excursion
                (when selected (goto-char (1- (region-end))))
                (cdr (google-colab--cell-bounds)))))
    (unless (save-excursion (goto-char start) (looking-at google-colab--cell-marker))
      (user-error "The current cell needs a # %% marker to move"))
    (let* ((left (if backward
                     (or (save-excursion (goto-char start) (google-colab--find-cell-marker t))
                         (user-error "No previous marked Colab cell"))
                   start))
           (middle (if backward start end))
           (right (if backward
                      end
                    (when (= end (point-max)) (user-error "No next Colab cell"))
                    (save-excursion (goto-char end) (cdr (google-colab--cell-bounds)))))
           (moved-end (if backward (+ left (- end start) (if (eq (char-before end) ?\n) 0 1)) right)))
      (unless (<= (point-min) left right (point-max))
        (user-error "The cell move extends beyond the accessible buffer"))
      (when (save-restriction
              (narrow-to-region left right)
              (google-colab--sections))
        (user-error "Cannot move code cells across a section heading"))
      (when selected (goto-char start))
      (google-colab--transpose-cells left middle right)
      (when selected
        (if point-after-mark
            (progn (set-mark (point)) (goto-char moved-end))
          (set-mark moved-end))
        (activate-mark)))))

(defun google-colab--section-hidden-content-p (bounds heading)
  "Return non-nil if the section at BOUNDS with HEADING has folded code or children."
  (save-restriction
    (widen)
    (let ((start (if (google-colab--cell-executable-p bounds heading)
                     (google-colab--separator-end (car bounds))
                   (cdr bounds))))
      (seq-some (lambda (overlay)
                  (memq (overlay-get overlay 'invisible) '(google-colab-section google-colab-code-cell)))
                (overlays-in start (google-colab--section-end bounds (car heading)))))))

(defun google-colab--move-section (backward)
  "Move a section and all its descendants among its siblings.
Move BACKWARD if non-nil.  Return non-nil after moving a section."
  (unless (use-region-p)
    (let ((bounds (google-colab--cell-bounds)))
      (when-let ((heading (google-colab--section-heading bounds)))
        (let* ((start (car bounds))
               (level (car heading))
               (sections (seq-filter (lambda (section) (<= (nth 1 section) level))
                                     (save-restriction (widen) (google-colab--sections))))
               previous)
          (while (and sections (< (caar sections) start))
            (setq previous (pop sections)))
          (unless (eql (caar sections) start)
            (user-error "The section is outside the accessible buffer"))
          (let* ((next (cadr sections))
                 (sibling (if backward previous next))
                 (left (if backward (car sibling) start))
                 (middle (if backward start (car sibling)))
                 (following (if backward next (nth 2 sections)))
                 (right (or (car following) (save-restriction (widen) (point-max)))))
            (unless (eql (nth 1 sibling) level)
              (user-error "No %s Colab section at this level" (if backward "previous" "next")))
            (unless (<= (point-min) left right (point-max))
              (user-error "The section move extends beyond the accessible buffer"))
            (google-colab--transpose-cells left middle right t)))
        t))))

(defun google-colab-move-cell-next (&optional include-section)
  "Move the current or selected marked cells below the next cell.
Interactively, move a section and its descendants after its next sibling.
From Lisp, pass INCLUDE-SECTION non-nil to move the whole section."
  (interactive (list t))
  (unless (and include-section (google-colab--move-section nil))
    (google-colab--move-cell nil)))

(defun google-colab-move-cell-previous (&optional include-section)
  "Move the current or selected marked cells above the previous cell.
Interactively, move a section and its descendants before its previous sibling.
From Lisp, pass INCLUDE-SECTION non-nil to move the whole section."
  (interactive (list t))
  (unless (and include-section (google-colab--move-section t))
    (google-colab--move-cell t)))

(defun google-colab--remove-cell-display (start end)
  "Remove Colab output and cell status overlays between START and END."
  (google-colab--clear-cell-output start end)
  (remove-overlays start end 'google-colab-cell-status t))

(defun google-colab--forget-last-cells (&optional start end)
  "Forget last runs in the current buffer, limited to START through END if set."
  (maphash (lambda (session location)
             (when (and (eq (marker-buffer location) (current-buffer))
                        (or (not start) (and (<= start location) (< location end))))
               (remhash session google-colab--last-cells)
               (force-mode-line-update t)))
           google-colab--last-cells))

(defun google-colab-delete-cell (&optional include-section)
  "Delete the current Python cell and save its source in the kill ring.
Interactively, delete the whole section when point is on its heading.
From Lisp, pass INCLUDE-SECTION non-nil to include the section's contents."
  (interactive (list t))
  (barf-if-buffer-read-only)
  (let* ((bounds (google-colab--cell-bounds))
         (start (car bounds))
         (section-end (when include-section
                        (save-restriction
                          (widen)
                          (let ((cell (google-colab--cell-bounds)))
                            (when (= (car cell) start)
                              (google-colab--section-end cell))))))
         (end (or section-end (cdr bounds)))
         (process (google-colab--execution))
         (location (and process (process-get process 'google-colab-location))))
    (when (> end (point-max))
      (user-error "The section extends beyond the accessible buffer"))
    (when (and location (eq (marker-buffer location) (current-buffer))
               (< start location) (<= location end))
      (set-marker location nil))
    (google-colab--forget-last-cells start end)
    (google-colab--remove-cell-display start end)
    (kill-region start end)
    (when section-end
      (google-colab--refresh-preview-at start))))

(defun google-colab--cell-leading-padding ()
  "Return the newlines needed for two blank lines before point."
  (unless (bobp)
    (save-excursion
      (let ((remaining 2)
            (line (if (bolp) -1 0)))
        (while (and (> remaining 0)
                    (= (forward-line line) 0)
                    (looking-at-p "[ \t]*$"))
          (cl-decf remaining)
          (setq line -1))
        (make-string remaining ?\n)))))

(defun google-colab--insert-cell-at (position body &optional heading)
  "Insert a cell with BODY at POSITION and leave point at the end of BODY.
Leave two blank lines around the cell.  Add HEADING to the separator if supplied."
  (barf-if-buffer-read-only)
  (when (save-excursion (nth 3 (syntax-ppss position)))
    (user-error "Close the Python string before inserting a cell"))
  (google-colab--goto-section nil position)
  (let ((suffix (if (string-empty-p body) "\n\n" "\n\n\n"))
        (outputs (seq-filter (lambda (overlay) (overlay-get overlay 'google-colab-output-at-end))
                             (overlays-in position position))))
    (insert (concat (unless (bolp) "\n")
                    (google-colab--cell-leading-padding)
                    "# %%" (when heading (concat " " heading)) "\n" body suffix))
    ;; An output at the old buffer end belongs to the preceding cell.
    (dolist (overlay outputs)
      (move-overlay overlay position position)
      (google-colab--set-output-at-end overlay nil)
      (google-colab--refresh-output-visibility overlay))
    (deactivate-mark)
    (backward-char (length suffix))))

(defun google-colab-insert-code-cell ()
  "Insert a blank code cell below the current cell with two blank lines of padding."
  (interactive)
  (google-colab--insert-cell-at (cdr (google-colab--cell-bounds)) ""))

(defun google-colab-insert-section (title &optional level)
  "Insert a section with heading TITLE immediately after the focused cell.
With a numeric prefix argument, use LEVEL as the heading depth."
  (interactive (list (read-string "Colab section title: ") (prefix-numeric-value current-prefix-arg)))
  (setq title (string-trim title)
        level (or level 1))
  (unless (and (integerp level) (> level 0))
    (user-error "The section level must be a positive integer"))
  (unless (and (not (string-empty-p title)) (not (string-match-p "[\r\n]" title)))
    (user-error "Enter a nonempty section title on one line"))
  (google-colab--insert-cell-at (cdr (google-colab--cell-bounds))
                               "# " (concat (make-string level ?#) " " title)))

(defun google-colab-split-cell ()
  "Split the current Python cell at point and move into the new cell."
  (interactive)
  (barf-if-buffer-read-only)
  (when (or (nth 3 (syntax-ppss))
            (save-excursion
              (beginning-of-line)
              (looking-at google-colab--cell-marker)))
    (user-error "Place point outside strings and cell markers to split a Colab cell"))
  (pcase-let* ((bounds (google-colab--cell-bounds))
               (`(,start . ,end) bounds)
               (preview (google-colab--section-preview-at start))
               (fold (google-colab--section-fold-at start))
               (body-folds (seq-filter (lambda (overlay)
                                         (eq (overlay-get overlay 'invisible) 'google-colab-code-cell))
                                       (overlays-in start end)))
               (limit (copy-marker end t))
               (process (google-colab--execution))
               (location (and process (process-get process 'google-colab-location))))
    (unwind-protect
        (progn
          (atomic-change-group
            (when (and (eolp) (not (eobp)))
              (forward-char))
            (unless (bolp)
              (insert "\n"))
            (insert "# %%\n")
            (when (looking-at google-colab--cell-marker)
              (save-excursion (insert "\n"))))
          (when preview
            (google-colab--discard-section-preview preview))
          (when fold
            (google-colab--unfold-section fold))
          (mapc #'google-colab--unfold-section body-folds)
          (when (and location (eq (marker-buffer location) (current-buffer))
                     (< start location) (<= location limit))
            (set-marker location nil))
          (google-colab--clear-cell-output start limit)
          (remove-overlays start limit 'google-colab-cell-status t)
          (deactivate-mark))
      (set-marker limit nil))))

(defun google-colab-clear-cell-output ()
  "Clear the inline Colab result of the focused cell."
  (interactive)
  (let ((bounds (google-colab--cell-bounds)))
    (google-colab--clear-cell-output (car bounds) (cdr bounds))))

(defun google-colab--align-cell-status (overlay after &rest _)
  "Align the status OVERLAY with its separator AFTER an edit."
  (when (and after (overlay-buffer overlay))
    (with-current-buffer (overlay-buffer overlay)
      (save-restriction
        (widen)
        (save-excursion
          (goto-char (overlay-start overlay))
          (if (and (bolp) (looking-at-p google-colab--cell-marker))
              (move-overlay overlay (point) (line-end-position))
            (delete-overlay overlay)))))))

(defun google-colab--cell-status-overlay (start session)
  "Return the display overlay for the cell header at START, owned by SESSION."
  (save-excursion
    (goto-char start)
    (when (looking-at google-colab--cell-marker)
      (let ((overlay (or (google-colab--status-overlay-at start)
                         (make-overlay start (line-end-position) nil t nil))))
        (overlay-put overlay 'google-colab-cell-status t)
        (overlay-put overlay 'google-colab-cell-session session)
        (overlay-put overlay 'evaporate t)
        (overlay-put overlay 'modification-hooks '(google-colab--align-cell-status))
        (overlay-put overlay 'insert-in-front-hooks '(google-colab--align-cell-status))
        (overlay-put overlay 'insert-behind-hooks '(google-colab--align-cell-status))
        overlay))))

(defun google-colab--clear-session-cell-status (session)
  "Remove cell status badges and the last cell marker for SESSION."
  (remhash session google-colab--last-cells)
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (save-restriction
        (widen)
        (let (changed)
          (dolist (overlay (overlays-in (point-min) (point-max)))
            (when (and (overlay-get overlay 'google-colab-cell-status)
                       (equal session (or (overlay-get overlay 'google-colab-cell-session)
                                          (google-colab--session-name))))
              (delete-overlay overlay)
              (setq changed t)))
          (when (and changed font-lock-mode)
            (font-lock-flush)))))))

(defun google-colab--cell-status-label (state fringe separator-face)
  "Return the label for STATE with SEPARATOR-FACE, or a bitmap for FRINGE."
  (pcase-let ((`(,symbol ,bitmap ,face ,help)
               (pcase state
                 ('queued '("…" google-colab-running shadow "Colab cell queued"))
                 ('running '("…" google-colab-running shadow "Colab cell running"))
                 ('success '("✓" google-colab-succeeded success "Last Colab run succeeded"))
                 ('failed '("✗" google-colab-failed error "This cell’s last Colab run failed"))
                 ('interrupted '("■" google-colab-interrupted warning "Colab run ended after an interrupt request")))))
    (if fringe
        (propertize " " 'display (list 'left-fringe bitmap face) 'help-echo help)
      (let ((label (propertize (format " %s " symbol)
                              'face (list face separator-face) 'help-echo help)))
        (put-text-property 0 1 'cursor t label)
        label))))

(defun google-colab--refresh-cell-status (overlay)
  "Show the running, queued, or last completed status on OVERLAY."
  (let* ((last-state (google-colab--display-cell-state overlay))
         (state (if (and (not (eq last-state 'running))
                         (> (or (overlay-get overlay 'google-colab-cell-queued) 0) 0))
                    'queued
                  last-state))
         (window (with-current-buffer (overlay-buffer overlay)
                   (when (and state google-colab-cell-status-in-fringe)
                     (or (get-buffer-window (current-buffer) t) (selected-window)))))
         (fringe (and window (display-graphic-p (window-frame window))
                      (>= (car (window-fringes window)) google-colab--status-bitmap-width)))
         (label (when state
                  (google-colab--cell-status-label state fringe (google-colab--separator-face last-state)))))
    (overlay-put overlay 'help-echo (when label (get-text-property 0 'help-echo label)))
    (overlay-put overlay 'before-string (when fringe label))
    (overlay-put overlay 'after-string (unless fringe label))))

(defun google-colab--find-parent-heading (level)
  "Search backward from a LEVEL heading for a heading at a shallower level."
  (when (> level 1)
    (let ((regexp (format google-colab--section-heading-format (format "\\{1,%d\\}" (1- level)))))
      (when-let ((parent (google-colab--find-cell-marker t nil nil regexp)))
        (goto-char parent)
        (google-colab--heading-at-point)))))

(defun google-colab--refresh-separator-status (overlay)
  "Refresh the status icon and separator face for OVERLAY."
  (google-colab--refresh-cell-status overlay)
  (with-current-buffer (overlay-buffer overlay)
    (when font-lock-mode
      (save-restriction
        (widen)
        (save-excursion
          (goto-char (overlay-start overlay))
          (font-lock-flush (point) (line-beginning-position 2)))))))

(defun google-colab--set-cell-status (overlay state)
  "Display STATE on OVERLAY."
  (when (and overlay (overlay-buffer overlay))
    (overlay-put overlay 'google-colab-cell-state state)
    (google-colab--refresh-separator-status overlay)))

(defun google-colab--change-cell-queued (overlay change)
  "Adjust the pending run count on OVERLAY by CHANGE and update its label."
  (when (and overlay (overlay-buffer overlay))
    (let ((count (or (overlay-get overlay 'google-colab-cell-queued) 0)))
      (overlay-put overlay 'google-colab-cell-queued (+ count change))
      (google-colab--refresh-cell-status overlay))))

(defun google-colab--change-entry-queued (entry change)
  "Adjust the queued count for ENTRY's cell and section heading by CHANGE."
  (let ((badge (google-colab--entry-badge entry))
        (heading (car (google-colab--entry-section-run entry))))
    (google-colab--change-cell-queued badge change)
    (unless (eq badge heading)
      (google-colab--change-cell-queued heading change))))

(defun google-colab--set-section-running (overlay running)
  "Show or clear the running indicator for a section batch on OVERLAY."
  (when (and overlay (overlay-buffer overlay)
             (not (eq running (overlay-get overlay 'google-colab-section-running))))
    (overlay-put overlay 'google-colab-section-running running)
    (google-colab--refresh-separator-status overlay)))

(defun google-colab--filter (process chunk)
  "Collect output CHUNK from PROCESS."
  (let* ((ansi-color-context (process-get process 'google-colab-ansi-context))
         (text (ansi-color-filter-apply chunk)))
    (process-put process 'google-colab-ansi-context ansi-color-context)
    (unless (string-empty-p text)
      (process-put process 'google-colab-output (cons text (process-get process 'google-colab-output)))))
  (when-let ((location (process-get process 'google-colab-location)))
    (when (and (marker-buffer location) (not (process-get process 'google-colab-output-timer)))
      (process-put process 'google-colab-output-timer
                   (run-at-time 0.2 nil #'google-colab--show-streaming-output process)))))

(defun google-colab--output (process &optional limit)
  "Return clean PROCESS output, optionally limited to the last LIMIT characters."
  (let ((chunks (process-get process 'google-colab-output))
        (notices (concat "^\\[colab\\] \\(?:A new version of Colab CLI is available:"
                         "\\|You can run 'colab update\\|Run 'colab update\\|To silence this check,\\).*"
                         "\\(?:\n\\|\\'\\)"))
        parts)
    (if limit
        ;; Include the prefix of a CLI notice that crosses the tail boundary.
        (let ((remaining (+ limit 256)))
          (while (and chunks (> remaining 0))
            (let* ((chunk (pop chunks))
                   (size (length chunk)))
              (push (substring chunk (max 0 (- size remaining))) parts)
              (cl-decf remaining size))))
      (setq parts (reverse chunks)))
    (let ((output (replace-regexp-in-string notices "" (apply #'concat parts))))
      (if limit (substring output (max 0 (- (length output) limit))) output))))

(defun google-colab--strip-image-notice (output plot)
  "Remove the CLI notice about PLOT from OUTPUT."
  (let ((notice (regexp-quote (format "[Image saved to: %s]" plot))))
    (replace-regexp-in-string (concat "^" notice "\\(?:\n\\|\\'\\)") "" output)))

(defun google-colab--execution-output-location (process)
  "Return the display location for PROCESS if it still ends its original cell."
  (when-let* ((location (process-get process 'google-colab-location))
              (source (marker-buffer location)))
    (let ((indicator (process-get process 'google-colab-cell-indicator)))
      (when (or (not indicator)
                (and (eq (overlay-buffer indicator) source)
                     (with-current-buffer source
                       (save-restriction
                         (widen)
                         (save-excursion
                           (goto-char (overlay-start indicator))
                           (let ((end (cdr (google-colab--cell-bounds))))
                             (when (<= (point) location end)
                               (goto-char location)
                               (skip-chars-forward " \t\n\r\f\v" end)
                               (= (point) end))))))))
        location))))

(defun google-colab--show-streaming-output (process)
  "Display the latest text from an active cell PROCESS."
  (process-put process 'google-colab-output-timer nil)
  (when-let* (((process-live-p process))
              (location (google-colab--execution-output-location process)))
    (let ((plot (process-get process 'google-colab-plot)))
      (google-colab--show-output
       (google-colab--strip-image-notice (google-colab--output process 32768) plot)
       nil location
       (lambda () (google-colab--strip-image-notice (google-colab--output process) plot))))))

(defun google-colab--mode-line-sessions ()
  "Return the session names monitored by buffers with Colab mode enabled."
  (let (sessions)
    (dolist (buffer (buffer-list) (delete-dups sessions))
      (when (buffer-local-value 'google-colab-mode buffer)
        (push (with-current-buffer buffer (google-colab--session-name)) sessions)))))

(defun google-colab--query (name arguments receive)
  "Run a background Colab query named NAME with ARGUMENTS and call RECEIVE."
  (unless (process-live-p (get-process name))
    (let ((default-directory (expand-file-name "~/")))
      (condition-case nil
          (process-send-eof
           (make-process :name name :connection-type 'pipe :noquery t
                         :command (cons "colab" arguments) :filter #'google-colab--filter
                         :sentinel (lambda (process _event)
                                     (when (memq (process-status process) '(exit signal))
                                       (funcall receive (zerop (process-exit-status process))
                                                (google-colab--output process))
                                       (force-mode-line-update t)))))
        (file-error
         (funcall receive nil "")
         (force-mode-line-update t))))))

(defun google-colab--read-session-info (available output)
  "Extract connection, machine type, and execution state from CLI OUTPUT.
AVAILABLE is non-nil when the CLI status command succeeded."
  (cond
   ((and available (string-match "| Hardware: \\([^|\n]+\\).*| Status: \\(IDLE\\|BUSY\\)" output))
    (let ((machine (string-trim (match-string 1 output)))
          (state (if (equal (match-string 2 output) "IDLE") "Idle" "Running")))
      (when (string-match "| Shape: \\([^|\n]+\\)" output)
        (let ((shape (string-trim (match-string 1 output))))
          (unless (member shape '("Standard" "STANDARD" "-" "N/A"))
            (setq machine (concat machine " " shape)))))
      (list "Connected" machine state)))
   ((string-match-p "^\\[colab\\] \\(?:Session '[^'\n]+' not found\\|No active sessions\\)\\.$" output)
    '("Offline" nil nil))
   (t '("Unavailable" nil nil))))

(defun google-colab--refresh-session-info (session)
  "Refresh the cached status of SESSION when no command is using it."
  (let ((command (google-colab--process-name session)))
    (unless (process-live-p (get-process command))
      (google-colab--query
       (concat "google-colab-status-" session) (list "status" "-s" session)
       (lambda (available output)
         (unless (process-live-p (get-process command))
           (let ((info (google-colab--read-session-info available output)))
             (when (equal (car info) "Offline")
               (remhash session google-colab--auth-results)
               (when (or (gethash session google-colab--last-cells)
                         (not (equal (car (gethash session google-colab--session-info)) "Offline")))
                 (google-colab--clear-session-cell-status session)))
             (puthash session info google-colab--session-info))))))))

(defun google-colab--refresh-mode-line ()
  "Refresh cached Colab status for buffers that display it."
  (let ((sessions (google-colab--mode-line-sessions)))
    (if (null sessions)
        (when google-colab--mode-line-timer
          (cancel-timer google-colab--mode-line-timer)
          (setq google-colab--mode-line-timer nil))
      (mapc #'google-colab--refresh-session-info sessions)
      (google-colab--query
       "google-colab-usage" '("usage")
       (lambda (available output)
         (setq google-colab--compute-units
               (when (and available (string-match "^Current balance: \\([0-9,.]+\\) compute units" output))
                 (match-string 1 output))
               google-colab--compute-unit-rate
               (when (and available (string-match "^Usage rate: \\([0-9,.]+\\)/hr" output))
                 (match-string 1 output))))))))

(defun google-colab--status-symbol (state)
  "Return the displayable mode-line icon for STATE as a string."
  (let* ((name (or state "Unknown"))
         (override (alist-get name google-colab-mode-line-status-symbols nil nil #'equal))
         (icon (if (characterp override) (char-to-string override) override)))
    (if (and (stringp icon) (seq-every-p #'char-displayable-p icon))
        icon
      (pcase-let ((`(,symbol . ,fallback)
                   (alist-get name google-colab--default-status-symbols '(?— . ?-) nil #'equal)))
        (char-to-string (if (char-displayable-p symbol) symbol fallback))))))

(defun google-colab--jump-to-last-cell (event)
  "Jump to the last run for the session on the mode line clicked in EVENT."
  (interactive "e")
  (let* ((window (posn-window (event-start event)))
         (session (with-current-buffer (window-buffer window) (google-colab--session-name)))
         (location (gethash session google-colab--last-cells))
         (source (and location (marker-buffer location))))
    (unless source
      (user-error "No recent Colab cell is available for this session"))
    (select-window window)
    (unless (eq source (current-buffer))
      (pop-to-buffer source))
    (unless (<= (point-min) location (point-max))
      (widen))
    (goto-char location)))

(defvar google-colab--runtime-icon-map
  (make-mode-line-mouse-map 'mouse-1 #'google-colab--jump-to-last-cell))

(defun google-colab--mode-line ()
  "Format the cached Colab status for the current buffer."
  (let* ((session (google-colab--session-name))
         (info (gethash session google-colab--session-info))
         (connection (or (car info) "Checking"))
         (online (equal connection "Connected"))
         (queued (length (gethash session google-colab--queues)))
         (last-cell (gethash session google-colab--last-cells))
         (can-jump (and last-cell (marker-buffer last-cell)))
         (process (get-process (google-colab--process-name session)))
         (auth-pending (gethash session google-colab--pending-auth))
         (auth (unless auth-pending (gethash session google-colab--auth-results)))
         (command (if auth-pending "auth"
                    (when (process-live-p process) (process-get process 'google-colab-command))))
         (running (pcase command
                    ("exec" (if (process-get process 'google-colab-cancelled) "Interrupting" "Running"))
                    ("new" "Starting")
                    ("stop" "Stopping")
                    ("restart-kernel" "Restarting")
                    ("auth" "Authenticating")
                    ("drivemount" "Mounting Drive")
                    (_ (nth 2 info))))
         (runtime-icon (propertize (google-colab--status-symbol (or running connection)) 'face
                                   (if (or online (equal running "Running"))
                                       'google-colab-mode-line-connected-face
                                     'shadow))))
    (when can-jump
      (add-text-properties 0 (length runtime-icon)
                           (list 'local-map google-colab--runtime-icon-map 'mouse-face 'mode-line-highlight)
                           runtime-icon))
    (propertize
     (replace-regexp-in-string
      "%" "%%"
      (format " %s:%s/%s/CU%s%s "
              (if online (propertize "Colab" 'face 'google-colab-mode-line-connected-face) "Colab")
              runtime-icon
              (or (nth 1 info) "—") (or google-colab--compute-units "?")
              (if google-colab--compute-unit-rate (format "(%s/hr)" google-colab--compute-unit-rate) ""))
      t t)
     'help-echo
     (string-join (delq nil (list (format "%s · %s" connection (or running "Unknown runtime state"))
                                  (format "Session %s" session)
                                  (when can-jump "Click the runtime icon to jump to the last run")
                                  (when (> queued 0) (format "Queued runs %d" queued))
                                  (when google-colab--compute-unit-rate
                                    (format "Usage rate %s CU/hr" google-colab--compute-unit-rate))
                                  (pcase auth
                                    ('success "GCP auth: OK")
                                    ('cancelled "GCP auth: Cancelled")
                                    ('failed "GCP auth: Failed"))))
                  "\n"))))

(defun google-colab--run (command arguments pending finish)
  "Run CLI COMMAND with ARGUMENTS and show PENDING.
Call FINISH with the exit status and output."
  (unless (executable-find "colab")
    (user-error "Colab is not available in exec-path"))
  (let* ((session (google-colab--session-name))
         (name (google-colab--process-name session))
         (timeout (and (equal command "exec") google-colab-execution-timeout))
         ;; Keep the CLI from wrapping table rows before Emacs can align them.
         (process-environment (if (equal command "exec")
                                  (cons "COLUMNS=1024" process-environment)
                                process-environment)))
    (when (and timeout (not (and (numberp timeout) (>= timeout 0))))
      (user-error "`google-colab-execution-timeout' must be nil or a nonnegative number"))
    (when (equal command "stop")
      (let ((execution (get-process name)))
        (when (and execution (equal (process-get execution 'google-colab-command) "exec"))
          (process-put execution 'google-colab-cancelled 'shutdown)
          (google-colab--discard-queue session)
          (delete-process execution))))
    (google-colab--ensure-idle session command)
    (let ((process (make-process :name name :connection-type 'pipe :noquery t
                                 :command (append (list "colab" command "-s" session)
                                                  (when timeout (list "--timeout" (number-to-string timeout)))
                                                  arguments)
                                 :filter #'google-colab--filter
                                 :sentinel (lambda (process _event)
                                             (when (memq (process-status process) '(exit signal))
                                               (when (and (member command '("new" "stop" "restart-kernel"))
                                                          (zerop (process-exit-status process)))
                                                 (remhash session google-colab--local-package-setups)
                                                 (when (equal command "stop")
                                                   (remhash session google-colab--auth-results))
                                                 (when (member command '("stop" "restart-kernel"))
                                                   (google-colab--clear-session-cell-status session)))
                                               (unwind-protect
                                                   (funcall finish (process-exit-status process)
                                                            (google-colab--output process))
                                                 (when (member command '("new" "stop" "restart-kernel"))
                                                   (google-colab--refresh-mode-line))
                                                 (force-mode-line-update t)))))))
      (process-put process 'google-colab-command command)
      (force-mode-line-update t)
      (message "%s (%s)" pending session)
      process)))

(defun google-colab--python-code (start end)
  "Return code between START and END, expanding Colab comment directives."
  (save-excursion
    (goto-char start)
    (let ((cursor start) chunks)
      (while (re-search-forward google-colab--directive end t)
        (let ((line (match-beginning 0))
              (line-end (match-end 0))
              (shell (match-string-no-properties 1)))
          (unless (save-excursion (nth 3 (syntax-ppss line)))
            (when (and (null shell) (not (string-blank-p (buffer-substring-no-properties start line))))
              (user-error "# %%%%time must be the first nonblank line of the code you run"))
            (push (buffer-substring-no-properties cursor line) chunks)
            (push (cond ((null shell) "%%time")
                        ((string-match "\\`pip[ \t]+install[ \t]+\\([^ \t].*\\)\\'" shell)
                         (concat "%pip install " (match-string 1 shell)))
                        (t (concat "!" shell)))
                  chunks)
            (setq cursor line-end))))
      (push (buffer-substring-no-properties cursor end) chunks)
      (apply #'concat (nreverse chunks)))))

(defun google-colab--cell-code (bounds &optional include-heading)
  "Return code between BOUNDS, excluding the Markdown note.
Return the separator for a text-only section if INCLUDE-HEADING."
  (save-excursion
    (goto-char (car bounds))
    (let* ((heading (google-colab--section-heading bounds))
           (code (google-colab--python-code (google-colab--cell-code-start bounds heading) (cdr bounds))))
      (if (and heading (string-blank-p code))
          (if include-heading (buffer-substring-no-properties (point) (line-end-position)) "")
        code))))

(defun google-colab--execution-error-p (output)
  "Return non-nil if OUTPUT contains an IPython error traceback.
Older Colab CLI versions can print these tracebacks and exit successfully."
  (let ((case-fold-search nil))
    (or (string-match-p "^-+[ \t]*\\(?:\n[ \t]*\\)?[[:word:]_.]+[ \t]+Traceback (most recent call last)" output)
        (string-match-p "^Traceback (most recent call last):\n[ \t]+File " output)
        (string-match-p
         (concat "^[ \t]+\\(?:File \"[^\"\n]+\"\\|Cell In\\[[0-9]+\\]\\), line [0-9]+\n"
                 "\\(?: +[^\n]*\n\\)*\\(?:SyntaxError\\|IndentationError\\|TabError\\):")
         output))))

(defun google-colab--foreground-p ()
  "Return non-nil when Emacs has focus and the pointer is over it."
  (and (seq-some (lambda (frame) (eq (frame-focus-state frame) t)) (frame-list))
       (pcase-let ((`(,frame ,x . ,y) (mouse-pixel-position)))
         (and (frame-live-p frame)
              (or (not (and (integerp x) (integerp y)))
                  (and (eq (frame-visible-p frame) t)
                       (<= 0 x) (< x (frame-pixel-width frame))
                       (<= 0 y) (< y (frame-pixel-height frame))))))))

(defun google-colab--notify-run-end (session failed)
  "Send a desktop notification for SESSION, using FAILED to choose the title."
  (when (and google-colab-notify-on-completion (not (google-colab--foreground-p)))
    (let* ((command google-colab-notification-command)
           (notify (if command
                       (executable-find (car command))
                     (or (executable-find "dunstify") (executable-find "notify-send")))))
      (when notify
        (ignore-errors
          (make-process :name "google-colab-notification"
                        :command (append (list notify)
                                         (if command (cdr command) '("-a" "Google Colab" "--"))
                                         (list (if failed "Colab run failed" "Colab run finished") session))
                        :noquery t :sentinel #'ignore))))))

(defun google-colab--send-code (code start end &optional cell section-run)
  "Run CODE from START and show its result at END, then advance the queue.
When CELL is non-nil, clear previous output and show a cell status icon.
SECTION-RUN contains the heading overlay, last-cell flag and explicit-run flag."
  (let ((session (google-colab--session-name))
        (plot (make-temp-file (expand-file-name "emacs-colab-"
                                               (or (getenv "XDG_RUNTIME_DIR") temporary-file-directory))
                              nil ".png"))
        (location (copy-marker end))
        indicator
        process)
    (unwind-protect
        (setq process
              (google-colab--run
               "exec" (list "--output-image" plot) "Running cell on Colab…"
               (lambda (status output)
                 (when-let ((timer (process-get process 'google-colab-output-timer)))
                   (cancel-timer timer))
                 (let ((cancelled (process-get process 'google-colab-cancelled))
                       (failed (or (not (zerop status)) (google-colab--execution-error-p output)))
                       completed)
                   (unwind-protect
                       (progn
                         (google-colab--set-cell-status
                          indicator (cond (cancelled 'interrupted) (failed 'failed) (t 'success)))
                         (cond ((eq cancelled 'shutdown) (message "Colab cell cancelled for shutdown (%s)" session))
                               (cancelled (message "Colab cell run ended after an interrupt request (%s)" session))
                               ((not (zerop status)) (message "Colab cell failed (exit %d, %s)" status session))
                               (failed (message "Colab cell failed (%s)" session))
                               (t (message "Colab cell finished (%s)" session)))
                         (when-let ((display-at (google-colab--execution-output-location process)))
                           (google-colab--show-output (google-colab--strip-image-notice output plot) plot display-at))
                         (setq completed t))
                     (set-marker location nil)
                     (when (and section-run (or (cadr section-run) failed cancelled (not completed)
                                                (process-get process 'google-colab-queue-discarded)))
                       (let ((heading (car section-run)))
                         (when (and (caddr section-run) completed (not cancelled))
                           (cond (failed (google-colab--set-cell-status heading 'failed))
                                 ((cadr section-run) (google-colab--set-cell-status heading 'success))))
                         (google-colab--set-section-running heading nil)))
                     (when (and completed (not cancelled)
                                (or failed (not (gethash session google-colab--queues))))
                       (google-colab--notify-run-end session failed))
                     (if (and completed (not failed) (not cancelled))
                         (condition-case err
                             (google-colab--run-next session)
                           (error (message "Colab queue stopped: %s" (error-message-string err))))
                       (google-colab--discard-queue session))
                     (delete-file plot))))))
      (unless process
        (set-marker location nil)
        (delete-file plot)))
    (process-put process 'google-colab-location location)
    (process-put process 'google-colab-plot plot)
    (process-put process 'google-colab-section-heading (car section-run))
    (if cell
        (progn
          (google-colab--clear-cell-output start end)
          (setq indicator (google-colab--cell-status-overlay start session))
          (process-put process 'google-colab-cell-indicator indicator)
          (google-colab--set-cell-status indicator 'running))
      (google-colab--clear-result-at end))
    (process-send-string process code)
    (puthash session (copy-marker start t) google-colab--last-cells)
    (add-hook 'kill-buffer-hook #'google-colab--forget-last-cells nil t)
    (force-mode-line-update t)
    (process-send-eof process)))

(defun google-colab--queue-entry (code start end &optional cell)
  "Capture CODE between START and END for a queued run.
When CELL is non-nil, START identifies a whole cell."
  (when (string-blank-p code)
    (user-error "There is no Colab code to run"))
  (google-colab--make-entry :code code :start (copy-marker start t) :end (copy-marker end) :cell cell))

(defun google-colab--reset-batch-display (pending &optional waiting active-location)
  "Clear old cell statuses and outputs for the batch starting at PENDING.
With WAITING, preserve active cells and output ending at ACTIVE-LOCATION."
  (when-let* ((first (car pending))
              (count (if waiting (length pending) (google-colab--entry-batch-size first))))
    (unless waiting
      (setf (google-colab--entry-batch-size first) nil))
    (dotimes (_ count)
      (let* ((entry (pop pending))
             (badge (google-colab--entry-badge entry))
             (end (google-colab--entry-end entry)))
        (when (and (google-colab--entry-cell entry)
                   (not (and waiting
                             (or (and badge (eq (overlay-get badge 'google-colab-cell-state) 'running))
                                 (and active-location (marker-buffer active-location)
                                      (eq (marker-buffer active-location) (marker-buffer end))
                                      (= active-location end))))))
          (google-colab--set-cell-status badge nil)
          (when-let* ((start (google-colab--entry-start entry))
                      (buffer (marker-buffer start)))
            (with-current-buffer buffer
              (save-restriction
                (widen)
                (google-colab--clear-cell-output start end)))))))))

(defun google-colab--discard-queue (session &optional execution)
  "Discard waiting runs for SESSION and update their indicators.
With EXECUTION, keep the active process and its heading registered."
  (let ((active-heading (when execution
                          (process-put execution 'google-colab-queue-discarded t)
                          (process-get execution 'google-colab-section-heading))))
    (dolist (entry (gethash session google-colab--queues))
      (google-colab--change-entry-queued entry -1)
      (let ((heading (car (google-colab--entry-section-run entry))))
        (unless (eq heading active-heading)
          (google-colab--set-section-running heading nil))))
    (if execution
        (puthash session nil google-colab--queues)
      (remhash session google-colab--queues))))

(defun google-colab--local-import-packages (root source)
  "Find local Python modules or packages under ROOT imported by SOURCE."
  (when-let* (((string-match-p (rx symbol-start (or "import" "from") symbol-end) source))
              (python (executable-find "python3")))
    (with-temp-buffer
      (insert source)
      (let ((coding-system-for-read 'utf-8-unix)
            (coding-system-for-write 'utf-8-unix))
        (when (eq 0 (call-process-region
                     (point-min) (point-max) python t '(t nil) nil "-I" "-S" "-X" "utf8" "-c"
                     (concat "import ast, sys\n"
                             "try:\n"
                             "    tree = ast.parse(sys.stdin.read())\n"
                             "except SyntaxError:\n"
                             "    sys.exit()\n"
                             "for node in ast.walk(tree):\n"
                             "    if isinstance(node, ast.Import):\n"
                             "        for alias in node.names:\n"
                             "            print(alias.name)\n"
                             "    elif isinstance(node, ast.ImportFrom) and node.level == 0:\n"
                             "        print(node.module)\n"
                             "        for alias in node.names:\n"
                             "            print(node.module + '.' + alias.name)\n")))
          (let (packages)
            (dolist (module (split-string (buffer-string) "\n" t))
              (when (string-match-p (rx string-start (+ (any alnum "_"))
                                        (* "." (+ (any alnum "_"))) string-end) module)
                (let* ((name (car (split-string module "\\.")))
                       (path (expand-file-name name root))
                       (module-file (concat path ".py"))
                       (nested (expand-file-name (subst-char-in-string ?. ?/ module) root)))
                  (cond
                   ((and (file-in-directory-p path root)
                         (file-regular-p (expand-file-name "__init__.py" path)))
                    (push name packages))
                   ((and (file-in-directory-p module-file root) (file-regular-p module-file))
                    (push (concat name ".py") packages))
                   ((and (not (equal nested path))
                         (file-in-directory-p nested root)
                         (or (file-regular-p (concat nested ".py"))
                             (file-directory-p nested)))
                    (push name packages))))))
            (delete-dups (nreverse packages))))))))

(defun google-colab--local-package-files (root packages)
  "Resolve PACKAGES under ROOT and return their Python source files."
  (let (files)
    (dolist (package packages)
      (let ((path (expand-file-name package root)))
        (unless (and (not (file-name-absolute-p package)) (file-in-directory-p path root)
                     (not (file-equal-p path root)))
          (user-error "Colab package must be a path within the Python file's directory: %s" package))
        (let ((sources (cond ((file-directory-p path)
                              (directory-files-recursively path "\\.py\\'"))
                             ((and (file-regular-p path) (string-suffix-p ".py" path))
                              (list path)))))
          (unless sources (user-error "No Python files found in Colab package %s" package))
          (dolist (file sources)
            (unless (and (file-regular-p file) (file-in-directory-p file root))
              (user-error "Colab package source is outside the Python file's directory: %s" file))
            (push file files)))))
    (delete-dups (nreverse files))))

(defun google-colab--write-package-setup (script root files)
  "Write SCRIPT to make FILES relative to ROOT importable in Colab."
  (let ((coding-system-for-write 'utf-8-unix))
    (with-temp-file script
      (insert "def _emacs_colab_setup():\n"
              "    import base64, importlib, sys, tempfile\n"
              "    from pathlib import Path\n"
              "    root = Path(tempfile.mkdtemp(prefix='emacs-colab-'))\n"
              "    for name, data in [\n")
      (dolist (file files)
        (insert (format "        (%s, %s),\n"
                        (json-serialize (file-relative-name file root))
                        (json-serialize (with-temp-buffer
                                          (set-buffer-multibyte nil)
                                          (insert-file-contents-literally file)
                                          (base64-encode-string (buffer-string) t))))))
      (insert "    ]:\n"
              "        path = root / name\n"
              "        path.parent.mkdir(parents=True, exist_ok=True)\n"
              "        path.write_bytes(base64.b64decode(data))\n"
              "    sys.path.insert(0, str(root))\n"
              "    importlib.invalidate_caches()\n"
              "_emacs_colab_setup()\n"
              "del _emacs_colab_setup\n"
              "print('Emacs Colab package setup complete')\n"))))

(defun google-colab--prepare-local-packages (session root packages heading)
  "Send PACKAGES from ROOT to SESSION if needed and return the setup process.
HEADING indicates the active section during setup."
  (when packages
    (unless root
      (user-error "Local packages require a local Python file"))
    (let* ((kernel (ignore-errors (car (google-colab--kernel-connection session))))
           (setup (gethash session google-colab--local-package-setups))
           (ready (when (and kernel (equal (list kernel root) (seq-take setup 2))) (nth 2 setup)))
           (missing (seq-remove (lambda (package) (member package ready)) packages)))
      (when missing
        (let* ((files (google-colab--local-package-files root missing))
               (script (make-temp-file (expand-file-name "emacs-colab-packages-"
                                                         (or (getenv "XDG_RUNTIME_DIR") temporary-file-directory))
                                       nil ".py"))
               process)
          (unwind-protect
              (progn
                (google-colab--write-package-setup script root files)
                (setq process
                      (google-colab--run
                       "exec" (list "-f" script) "Loading local packages on Colab…"
                       (lambda (status output)
                         (unwind-protect
                             (progn
                               (when (process-get process 'google-colab-queue-discarded)
                                 (google-colab--set-section-running heading nil))
                               (cond
                                ((process-get process 'google-colab-cancelled)
                                 (google-colab--discard-queue session))
                                ((and (zerop status)
                                      (not (google-colab--execution-error-p output))
                                      (string-match-p "^Emacs Colab package setup complete[ \t]*$" output))
                                 (let ((kernel (ignore-errors (car (google-colab--kernel-connection session)))))
                                   (when kernel
                                     (puthash session (list kernel root (append ready missing))
                                              google-colab--local-package-setups)))
                                 (condition-case err
                                     (google-colab--run-next session (cons root packages))
                                   ((error quit) (message "Colab queue stopped: %s" (error-message-string err)))))
                                (t
                                 (google-colab--discard-queue session)
                                 (message "Colab local package setup failed: %s" (string-trim output)))))
                           (delete-file script)))))
                (process-put process 'google-colab-section-heading heading)
                (process-send-eof process)
                process)
            (unless process (delete-file script))))))))

(defun google-colab--run-next (session &optional packages-ready)
  "Start the oldest pending run for SESSION.
PACKAGES-READY is the source directory and package list just sent to the kernel."
  (let ((pending (gethash session google-colab--queues)))
    (if (null pending)
        (remhash session google-colab--queues)
      (condition-case err
          (let* ((entry (car pending))
                 (code (google-colab--entry-code entry))
                 (start (google-colab--entry-start entry))
                 (end (google-colab--entry-end entry))
                 (cell (google-colab--entry-cell entry))
                 (badge (google-colab--entry-badge entry))
                 (section-run (google-colab--entry-section-run entry))
                 (source (marker-buffer start)))
            (unless source
              (user-error "The queued Colab source buffer was closed"))
            (when (or (and badge (not (and (eq (overlay-buffer badge) source)
                                          (= (overlay-start badge) start))))
                      (and section-run (not (eq (overlay-buffer (car section-run)) source))))
              (user-error "The queued Colab cell marker changed"))
            (with-current-buffer source
              (let ((google-colab-session-name session))
                (save-excursion
                  (goto-char start)
                  (let* ((bounds (and cell (google-colab--cell-bounds)))
                         (current (if cell
                                      (google-colab--cell-code bounds (eq cell 'text))
                                    (google-colab--python-code start end))))
                    (unless (and (or (not cell) (= start (car bounds)))
                                 (or (not (eq cell 'text)) (google-colab--section-heading bounds))
                                 (equal (string-trim-right code) (string-trim-right current)))
                      (user-error "The queued Colab code changed"))
                    (let* ((stop (if cell (cdr bounds) end))
                           (root (when (and buffer-file-name (not (file-remote-p buffer-file-name)))
                                   (file-name-directory buffer-file-name)))
                           (packages (delete-dups
                                      (append (when root
                                                (google-colab--local-import-packages
                                                 root (buffer-substring-no-properties start stop)))
                                              (copy-sequence google-colab-local-packages)))))
                      (google-colab--set-section-running (car section-run) t)
                      (google-colab--reset-batch-display pending)
                      (when (or (equal packages-ready (cons root packages))
                                (not (google-colab--prepare-local-packages session root packages (car section-run))))
                        (puthash session (cdr pending) google-colab--queues)
                        (google-colab--change-entry-queued entry -1)
                        (google-colab--send-code code start stop cell section-run))))))))
        ((error quit)
         (google-colab--discard-queue session)
         (google-colab--set-section-running (car (google-colab--entry-section-run (car pending))) nil)
         (signal (car err) (cdr err)))))))

(defun google-colab--enqueue (entries)
  "Append ENTRIES to the current session's execution queue."
  (let* ((session (google-colab--session-name))
         (pending (gethash session google-colab--queues 'idle))
         (idle (eq pending 'idle))
         (process (google-colab--execution))
         (start-now (and idle
                         (not (gethash session google-colab--pending-auth))
                         (not (and (process-live-p process)
                                   (equal (process-get process 'google-colab-command) "drivemount"))))))
    (if start-now
        (google-colab--ensure-idle session)
      (when (or (gethash session google-colab--pending-interrupts)
                (and process (process-get process 'google-colab-cancelled)))
        (user-error "A Colab interrupt is already pending")))
    (dolist (entry entries)
      (when (google-colab--entry-cell entry)
        (setf (google-colab--entry-badge entry)
              (google-colab--cell-status-overlay (google-colab--entry-start entry) session)))
      (google-colab--change-entry-queued entry 1))
    (let ((queue (if idle entries (nconc pending entries))))
      (puthash session queue google-colab--queues)
      (if start-now
          (google-colab--run-next session)
        (google-colab--reset-batch-display entries t (when process (process-get process 'google-colab-location)))
        (force-mode-line-update t)
        (message "Colab queued runs: %d (%s)" (length queue) session)))))

(defun google-colab--inside-section-preview-p (position)
  "Return non-nil if POSITION is inside a section's titles-only preview."
  (save-restriction
    (widen)
    (save-excursion
      (seq-some (lambda (overlay)
                  (when-let* (((overlay-get overlay 'google-colab-preview-folds))
                              (start (overlay-start overlay))
                              ((< start position))
                              (bounds (progn (goto-char start) (google-colab--cell-bounds)))
                              (heading (google-colab--section-heading bounds)))
                    (< position (google-colab--section-end bounds (car heading)))))
                (overlays-in (point-min) position)))))

(defun google-colab--collapsed-section-p (bounds heading include-parent-preview)
  "Return non-nil if the section at BOUNDS with HEADING is folded or previewed.
With INCLUDE-PARENT-PREVIEW, include a parent's preview if content is hidden."
  (or (google-colab--section-fold-at (car bounds))
      (google-colab--section-preview-at (car bounds))
      (and include-parent-preview
           (google-colab--inside-section-preview-p (car bounds))
           (google-colab--section-hidden-content-p bounds heading))))

(defun google-colab--run-focused-cell (bounds section-end &optional skip-blank)
  "Run the cell at BOUNDS, or its section through SECTION-END.
With SKIP-BLANK, leave blank cells out of the queue."
  (unless (and section-end (google-colab--run-cells (car bounds) section-end (car bounds)))
    (let ((code (google-colab--cell-code bounds t)))
      (unless (and skip-blank (string-blank-p code))
        (let* ((heading (google-colab--section-heading bounds))
               (cell (if (and heading (not (google-colab--cell-executable-p bounds heading))) 'text t))
               (entry (google-colab--queue-entry code (car bounds) (cdr bounds) cell)))
          (google-colab--enqueue (list entry)))))))

(defun google-colab-run-cell ()
  "Run only the focused cell and leave point in place."
  (interactive)
  (google-colab--run-focused-cell (google-colab--cell-bounds) nil))

(defun google-colab-run-section ()
  "Run the current section and its descendants, regardless of folding."
  (interactive)
  (save-excursion
    (let* ((bounds (google-colab--cell-bounds))
           (heading (google-colab--section-heading bounds)))
      (goto-char (car bounds))
      (while (and (not heading) (google-colab--find-cell-marker t))
        (setq bounds (google-colab--cell-bounds)
              heading (google-colab--section-heading bounds)))
      (unless heading
        (user-error "No Colab section at point"))
      (google-colab--run-focused-cell bounds (google-colab--section-end bounds (car heading))))))

(defun google-colab-run-selection ()
  "Run or queue the active selection on Colab."
  (interactive)
  (unless (use-region-p) (user-error "Select Python code to run"))
  (let ((start (region-beginning)) (end (region-end)))
    (google-colab--enqueue (list (google-colab--queue-entry (google-colab--python-code start end) start end)))))

(defun google-colab-run-cell-and-next ()
  "Run only the focused cell, then visit the next cell in source order."
  (interactive)
  (let* ((bounds (google-colab--cell-bounds))
         (next (cdr bounds)))
    (google-colab--run-focused-cell bounds nil t)
    (when (< next (point-max))
      (deactivate-mark)
      (google-colab--goto-section nil next))))

(defun google-colab-run-cell-and-insert ()
  "Run only the focused cell, then insert a blank cell immediately after it."
  (interactive)
  (barf-if-buffer-read-only)
  (let ((bounds (google-colab--cell-bounds)))
    (google-colab--run-focused-cell bounds nil t)
    (google-colab--insert-cell-at (cdr bounds) "")))

(defun google-colab--collapsed-run-ranges (end)
  "Return the ordered ranges of folded or previewed sections up to END."
  (save-excursion
    (let (ranges)
      (dolist (overlay (overlays-in (point-min) end))
        (cond
         ((eq (overlay-get overlay 'invisible) 'google-colab-section)
          (goto-char (overlay-start overlay))
          (push (cons (google-colab--cell-start) (min (point-max) (1+ (overlay-end overlay)))) ranges))
         ((overlay-get overlay 'google-colab-preview-folds)
          (goto-char (overlay-start overlay))
          (let* ((bounds (google-colab--cell-bounds))
                 (heading (google-colab--section-heading bounds)))
            (when heading
              (push (cons (car bounds) (google-colab--section-end bounds (car heading))) ranges))))))
      (cl-sort ranges #'< :key #'car))))

(defun google-colab--attach-section-runs (entries section-start)
  "Group ordered ENTRIES by their outermost collapsed section or SECTION-START."
  (save-restriction
    (widen)
    (let ((session (google-colab--session-name))
          (ranges (unless section-start
                    (google-colab--collapsed-run-ranges (google-colab--entry-end (car (last entries))))))
          previous heading tail)
      (dolist (entry entries)
        (let ((position (google-colab--entry-start entry)))
          (while (and ranges (<= (cdar ranges) position))
            (pop ranges))
          (let ((group (or section-start (when (and ranges (<= (caar ranges) position)) (caar ranges)))))
            (unless (eq group previous)
              (when tail (setcar (cdr tail) t))
              (setq previous group
                    tail nil
                    heading (when group (google-colab--cell-status-overlay group session))))
            (when heading
              (setq tail (list heading nil (and section-start t)))
              (setf (google-colab--entry-section-run entry) tail)))))
      (when tail (setcar (cdr tail) t)))))

(defun google-colab--run-cells (start end &optional section-start)
  "Run code cells and text-only sections between START and END in order.
Return non-nil when cells were queued.  When SECTION-START is given, show
progress on that heading's separator."
  (let (cells pending-headings)
    (save-excursion
      (goto-char start)
      ;; A heading in the range can have descendant code beyond END.
      (while (and (< (point) (point-max)) (or (< (point) end) pending-headings))
        (let* ((bounds (google-colab--cell-bounds))
               (in-range (< (car bounds) end))
               (heading (google-colab--section-heading bounds))
               (level (car heading)))
          (when level
            (while (and pending-headings (>= (caar pending-headings) level))
              (pop pending-headings)))
          (cond
           ((google-colab--cell-executable-p bounds heading)
            ;; Skip standalone note runs for headings with executable descendants.
            (dolist (heading pending-headings)
              (setf (google-colab--entry-cell (cdr heading)) nil))
            (setq pending-headings nil)
            (when in-range
              (let ((code (google-colab--cell-code bounds)))
                (push (google-colab--queue-entry code (car bounds) (cdr bounds) t) cells))))
           ((and level in-range (not (eql (car bounds) section-start)))
            (let ((entry (google-colab--queue-entry (google-colab--cell-code bounds t)
                                                   (car bounds) (cdr bounds) 'text)))
              (push entry cells)
              (push (cons level entry) pending-headings))))
          (goto-char (cdr bounds)))))
    (setq cells (seq-filter #'google-colab--entry-cell cells))
    (cond
     (cells
      (setq cells (nreverse cells))
      (google-colab--attach-section-runs cells section-start)
      (setf (google-colab--entry-batch-size (car cells)) (length cells))
      (google-colab--enqueue cells)
      t)
     ((not section-start)
      (user-error "There are no nonempty Colab cells to run")))))

(defun google-colab-run-cells-before ()
  "Run code cells and text-only sections above the focused cell."
  (interactive)
  (google-colab--run-cells (point-min) (google-colab--cell-start)))

(defun google-colab-run-cells-below ()
  "Run code cells and text-only sections from the focused cell onward."
  (interactive)
  (google-colab--run-cells (google-colab--cell-start) (point-max)))

(defun google-colab-run-all-cells ()
  "Run all code cells and text-only sections in the accessible buffer."
  (interactive)
  (google-colab--run-cells (point-min) (point-max)))

(defun google-colab--kernel-connection (session)
  "Return the interrupt endpoint and proxy token for SESSION."
  (let* ((sessions (condition-case nil
                       (with-temp-buffer
                         (insert-file-contents "~/.config/colab-cli/sessions.json")
                         (json-parse-buffer))
                     ((file-error json-error) (user-error "Could not read the Colab CLI session file"))))
         (entry (and (hash-table-p sessions) (gethash session sessions)))
         (base (and (hash-table-p entry) (gethash "url" entry)))
         (kernel (and (hash-table-p entry) (gethash "kernel_id" entry)))
         (token (and (hash-table-p entry) (gethash "token" entry))))
    (unless (and (stringp base) (string-match-p "\\`https://[^/?#@[:space:]]+\\(?:/[^?#[:space:]]*\\)?\\'" base)
                 (stringp kernel) (string-match-p "\\`[a-zA-Z0-9_-]+\\'" kernel)
                 (stringp token) (not (string-blank-p token)) (not (string-match-p "[[:cntrl:]]" token)))
      (user-error "Colab kernel is not ready to interrupt"))
    (list (concat (string-trim-right base "/+") "/api/kernels/" kernel "/interrupt") token)))

(defun google-colab--request-interrupt (endpoint token callback)
  "Request a kernel interrupt at ENDPOINT using TOKEN.
Call CALLBACK with the HTTP status or a short error message."
  (let ((url-request-method "POST")
        (url-request-data "")
        (url-request-extra-headers
         `(("Authorization" . ,(concat "Bearer " token))
           ("X-Colab-Runtime-Proxy-Token" . ,token)
           ("X-Colab-Client-Agent" . "colab-cli")))
        (url-max-redirections 0)
        (url-http-attempt-keepalives nil)
        timer done)
    (cl-labels ((finish (status)
                  (unless done
                    (setq done t)
                    (when timer (cancel-timer timer))
                    (funcall callback status))))
      (condition-case nil
          (let ((response (url-retrieve endpoint
                                        (lambda (_status)
                                          (unwind-protect
                                              (finish (or (bound-and-true-p url-http-response-status)
                                                          "could not reach the Colab kernel"))
                                            (kill-buffer (current-buffer))))
                                        nil t t)))
            (unless done
              (with-current-buffer response
                (setq-local url-max-redirections 0))
              (setq timer (run-at-time 10 nil (lambda ()
                                               (finish "request timed out")
                                               (when (buffer-live-p response) (kill-buffer response)))))))
        (error (finish "could not reach the Colab kernel"))))))

(defun google-colab-interrupt ()
  "Interrupt the running Colab cell or cancel Google Cloud sign-in.
When interrupting a cell, stop any queued cells."
  (interactive)
  (let* ((session (google-colab--session-name))
         (cancel-auth (gethash session google-colab--pending-auth))
         (execution (google-colab--execution)))
    (if (functionp cancel-auth)
        (funcall cancel-auth)
      (unless (and (process-live-p execution) (equal (process-get execution 'google-colab-command) "exec"))
        (user-error "No Colab cell is running in %s" session))
      (when (or (gethash session google-colab--pending-interrupts)
                (eq (process-get execution 'google-colab-cancelled) 'interrupt))
        (user-error "A Colab interrupt is already pending"))
      (pcase-let ((`(,endpoint ,token) (google-colab--kernel-connection session)))
        (puthash session t google-colab--pending-interrupts)
        (google-colab--discard-queue session execution)
        (process-put execution 'google-colab-cancelled 'interrupt)
        (force-mode-line-update t)
        (message "Interrupting Colab cell…")
        (google-colab--request-interrupt
         endpoint token
         (lambda (status)
           (remhash session google-colab--pending-interrupts)
           (if (and (integerp status) (<= 200 status 299))
               (when (and (process-live-p execution)
                          (eq (process-get execution 'google-colab-cancelled) 'interrupt))
                 (google-colab--set-cell-status
                  (process-get execution 'google-colab-cell-indicator) 'interrupted)
                 (google-colab--set-section-running
                  (process-get execution 'google-colab-section-heading) nil)
                 (message "Colab interrupt acknowledged")
                 (run-at-time
                  3 nil
                  (lambda ()
                    (when (process-live-p execution)
                      (delete-process execution)))))
             (when (eq (process-get execution 'google-colab-cancelled) 'interrupt)
               (process-put execution 'google-colab-cancelled nil))
             (if (integerp status)
                 (message "Colab interrupt failed (HTTP %d)" status)
               (message "Colab interrupt failed: %s" status)))
           (force-mode-line-update t)))))))

(defvar-keymap google-colab-mode-map
  :doc "User-defined shortcuts for `google-colab-mode'.")

(defun google-colab--speed-cell-key (command)
  "Enable speed key COMMAND at the start of a Colab cell marker."
  (when (and google-colab-use-speed-keys
             (bolp)
             (looking-at-p google-colab--cell-marker)
             (not (nth 3 (syntax-ppss))))
    command))

(defun google-colab-speed-folding-key (command)
  "Return the speed key binding for folding COMMAND at point.
Allow folding on cell markers, section titles, and section fold ellipses.
Return `ignore' in a code cell body, and nil when no binding applies."
  (when google-colab-use-speed-keys
    (let ((bounds (google-colab--text-cell-bounds)))
      (cond
       ((not bounds)
        (or (save-excursion
              (beginning-of-line)
              (google-colab--speed-cell-key command))
            #'ignore))
       ((= (line-beginning-position) (car bounds))
        command)))))

(defun google-colab--note-table-region ()
  "Return the quoted note bounds when point is on a pipe-table line."
  (when (save-excursion (beginning-of-line) (looking-at-p "[ \t]*|"))
    (when-let ((region (google-colab--note-region (google-colab--cell-note (google-colab--cell-bounds)))))
      (when (<= (car region) (line-beginning-position) (point) (cdr region))
        region))))

;;;###autoload
(defun google-colab-toggle-note-images (&optional show)
  "Toggle inline images in the current cell note.
Resolve relative paths from the Python file's directory.
With prefix argument SHOW, show images even if some are already visible."
  (interactive "P")
  (let* ((note (google-colab--cell-note (google-colab--cell-bounds)))
         (region (or (google-colab--note-region note) (user-error "No Markdown note in this cell")))
         (start (car region))
         (end (cdr region)))
    (if (and (not show) (google-colab--note-images-with-property-p region 'google-colab-note-image))
        (progn
          (remove-overlays start end 'google-colab-note-image t)
          (let ((overlay (make-overlay start end)))
            (overlay-put overlay 'google-colab-note-images-hidden t)
            (overlay-put overlay 'evaporate t)))
      (unless (require 'markdown-mode nil t)
        (user-error "Install markdown-mode to show images in Colab notes"))
      (unless (display-images-p)
        (user-error "This Emacs frame cannot display images"))
      (remove-overlays start end 'google-colab-note-images-hidden t)
      (let ((source (current-buffer)))
        (google-colab--call-with-markdown-note
         region (lambda () (google-colab--display-markdown-note-images source (1- start))))))))

(defun google-colab--note-table-tab ()
  "Align the Markdown table and advance one field inside the current note."
  (interactive)
  (let* ((region (or (google-colab--note-table-region) (user-error "Point is outside a Colab note table")))
         (offset (- (point) (car region))))
    (unless (require 'markdown-mode nil t)
      (user-error "Install markdown-mode to edit tables in Colab notes"))
    (pcase-let ((`(,text . ,position)
                 (google-colab--call-with-markdown-note
                  region
                  (lambda ()
                    (goto-char (+ (point-min) offset))
                    (unless (markdown-table-at-point-p)
                      (user-error "Point is outside a Markdown table"))
                    (markdown-table-forward-cell)
                    (cons (buffer-substring-no-properties (point-min) (point-max)) (1- (point)))))))
      (replace-region-contents (car region) (cdr region) (lambda () text))
      (goto-char (+ (car region) position)))))

(defun google-colab--tab-key (command)
  "Choose the Markdown table command or the usual Colab folding COMMAND."
  (if (google-colab--note-table-region)
      #'google-colab--note-table-tab
    (google-colab-speed-folding-key command)))

(defalias 'google-colab-speed-toggle-section #'google-colab-toggle-section)

(defun google-colab--speed-delete-cell ()
  "Delete the Colab cell or the whole section at its heading."
  (interactive)
  (google-colab-delete-cell t))

(defun google-colab--speed-move-cell-next ()
  "Move the current Colab cell or whole section down."
  (interactive)
  (google-colab-move-cell-next t))

(defun google-colab--speed-move-cell-previous ()
  "Move the current Colab cell or whole section up."
  (interactive)
  (google-colab-move-cell-previous t))

(defun google-colab--resize-section-fold (fold section-end)
  "Resize FOLD to the section boundary at SECTION-END."
  (let ((start (overlay-start fold))
        (old-end (overlay-end fold))
        (end (if (< section-end (point-max)) (1- section-end) section-end)))
    (if (<= end start)
        (google-colab--unfold-section fold)
      (unless (= end old-end)
        (move-overlay fold start end)
        (google-colab--refresh-output-range (min old-end end) (max old-end end))))))

(defun google-colab--shifted-parent (start level promote)
  "Return the folded or previewed parent affected by shifting LEVEL at START."
  (save-excursion
    (goto-char start)
    (when-let* ((parent (google-colab--find-parent-heading (if promote level (1+ level))))
                ((= (cdr parent) (if promote (1- level) level)))
                (position (car parent))
                ((or (google-colab--section-fold-at position)
                     (google-colab--section-preview-at position))))
      position)))

(defun google-colab--resize-shifted-parent (parent start end promote)
  "Update PARENT's fold after shifting the section from START through END."
  (when parent
    (if-let ((fold (google-colab--section-fold-at parent)))
        (google-colab--resize-section-fold fold (if promote start end))
      (when-let ((preview (google-colab--section-preview-at parent)))
        (if promote
            (let (kept)
              (dolist (fold (cdr (overlay-get preview 'google-colab-preview-folds)))
                (when-let ((position (overlay-start fold)))
                  (if (< position start)
                      (push fold kept)
                    (google-colab--unfold-section fold))))
              (overlay-put preview 'google-colab-preview-folds (cons t kept)))
          (google-colab--open-folds-in-range start end)
          (google-colab--refresh-preview-at start end))))))

(defun google-colab--view-overlays (start end)
  "Return folding and preview overlays starting between START and END."
  (seq-filter (lambda (overlay)
                (and (<= start (overlay-start overlay)) (< (overlay-start overlay) end)
                     (or (overlay-get overlay 'google-colab-preview-folds)
                         (memq (overlay-get overlay 'invisible) '(google-colab-section google-colab-code-cell)))))
              (overlays-in start end)))

(defun google-colab--view-snapshot (start end)
  "Save fold positions and preview ownership between START and END."
  (save-restriction
    (widen)
    (list start (if (markerp end) (marker-position end) end)
          (mapcar (lambda (overlay)
                    (list overlay (overlay-start overlay) (overlay-end overlay)
                          (overlay-get overlay 'google-colab-preview-folds)))
                  (google-colab--view-overlays start end)))))

(defun google-colab--undo-section-view (snapshot restore)
  "Record the inverse view operation and apply SNAPSHOT when RESTORE is non-nil."
  (when (and restore google-colab-mode)
    (pcase-let ((`(,start ,end ,views) snapshot))
      (save-restriction
        (widen)
        (mapc #'delete-overlay (google-colab--view-overlays start end))
        (pcase-dolist (`(,overlay ,from ,to ,folds) views)
          (move-overlay overlay from to (current-buffer))
          (overlay-put overlay 'google-colab-preview-folds folds)
          (when-let ((kind (overlay-get overlay 'invisible)))
            (add-to-invisibility-spec (cons kind t))))
        (google-colab--refresh-output-range start end))))
  (push (list 'apply #'google-colab--undo-section-view snapshot (not restore)) buffer-undo-list))

(defun google-colab--shift-section-level (promote)
  "Demote the current section and descendants, or promote them if PROMOTE."
  (barf-if-buffer-read-only)
  (save-excursion
    (let* ((bounds (google-colab--cell-bounds))
           (start (car bounds))
           (heading (or (google-colab--section-heading bounds)
                        (user-error "No Colab section at point")))
           (level (car heading))
           (fold (google-colab--section-fold-at start))
           (preview (google-colab--section-preview-at start))
           (collapsed (google-colab--collapsed-section-p bounds heading t))
           (end (save-restriction
                  (widen)
                  (google-colab--section-end (google-colab--cell-bounds) level))))
      (when (and promote (= level 1))
        (user-error "The section is already at the top level"))
      (when (> end (point-max))
        (user-error "The section extends beyond the accessible buffer"))
      (let* ((old-end (copy-marker end))
             (parent (save-restriction (widen) (google-colab--shifted-parent start level promote)))
             (view-start (or parent start))
             (view-end (unless (eq buffer-undo-list t)
                         (save-restriction
                           (widen)
                           (copy-marker (if promote (google-colab--section-end (google-colab--cell-bounds) (1- level)) end)))))
             (sections (save-restriction
                         (narrow-to-region start end)
                         (nreverse (google-colab--sections)))))
        (unwind-protect
            (progn
              (let ((google-colab--changing-section-levels t)
                    (before-change-functions (remq #'google-colab--remember-section-levels before-change-functions))
                    (after-change-functions (remq #'google-colab--refontify-text-cell after-change-functions)))
                (atomic-change-group
                  (when view-end
                    (push (list 'apply #'google-colab--undo-section-view
                                (google-colab--view-snapshot view-start view-end) t)
                          buffer-undo-list))
                  (dolist (section sections)
                    (goto-char (car section))
                    (looking-at google-colab--section-heading-regexp)
                    (goto-char (match-beginning 1))
                    (if promote (delete-char 1) (insert "#")))))
              (goto-char start)
              (save-restriction
                (widen)
                (when collapsed
                  (let* ((new-level (+ level (if promote -1 1)))
                         (new-end (google-colab--section-end (google-colab--cell-bounds) new-level)))
                    (cond
                     (fold (google-colab--resize-section-fold fold new-end))
                     ((and preview (> new-end old-end))
                      (google-colab--refresh-preview-at old-end new-end))
                     ((and (not fold) (not preview) (not (google-colab--inside-section-preview-p start)))
                      (google-colab--preview-section start new-end t)))))
                (google-colab--resize-shifted-parent parent start old-end promote))
              ;; The view snapshots run after the text change in each direction.
              (when view-end
                (push (list 'apply #'google-colab--undo-section-view
                            (google-colab--view-snapshot view-start view-end) nil)
                      buffer-undo-list))
              (google-colab--refresh-section-guides)
              (when font-lock-mode
                (font-lock-flush start (point-max))))
          (set-marker old-end nil)
          (when view-end (set-marker view-end nil)))))))

(defun google-colab-promote-section ()
  "Decrease the level of the current section and its descendants."
  (interactive)
  (google-colab--shift-section-level t))

(defun google-colab-demote-section ()
  "Increase the level of the current section and its descendants."
  (interactive)
  (google-colab--shift-section-level nil))

(defun google-colab--speed-section-key (command)
  "Enable COMMAND at the start of a Colab section marker."
  (when (and (google-colab--speed-cell-key command) (google-colab--text-cell-bounds))
    command))

(defun google-colab-speed-key-help ()
  "Show the Colab speed keys in the echo area."
  (interactive)
  (cl-labels ((item (key action)
                (concat (propertize key 'face 'google-colab-speed-key-face) " " action)))
    (let ((rows '(("n/p" "next/previous cell" "f/b" "next/previous at same level")
                  ("u" "parent section" "N/P, Shift+↓/↑" "move cell or section")
                  ("r" "run and select next cell" "i" "interrupt")
                  ("q" "clear output" "d" "delete")
                  ("Tab" "cycle fold" "Shift+Tab" "cycle all folds")
                  ("Shift+Left" "promote section" "Shift+Right" "demote section"))))
      (message "%s\n%s\n%s" "Colab speed keys"
               (mapconcat (pcase-lambda (`(,left ,action ,right ,other-action))
                            (format "%-28s%s" (item left action) (item right other-action)))
                          rows "\n")
               (format "%-28s%s" (item "R" "run section") (item "?" "show this help"))))))

(defvar google-colab-speed-key-map
  (let ((map (make-sparse-keymap)))
    (dolist (binding '(("n" . google-colab-next-cell)
                       ("p" . google-colab-previous-cell)
                       ("f" . google-colab-next-sibling-section)
                       ("b" . google-colab-previous-sibling-section)
                       ("u" . google-colab-up-section)
                       ("r" . google-colab-run-cell-and-next)
                       ("R" . google-colab-run-section)
                       ("i" . google-colab-interrupt)
                       ("q" . google-colab-clear-cell-output)
                       ("N" . google-colab--speed-move-cell-next)
                       ("P" . google-colab--speed-move-cell-previous)
                       ("S-<down>" . google-colab--speed-move-cell-next)
                       ("S-<up>" . google-colab--speed-move-cell-previous)
                       ("d" . google-colab--speed-delete-cell)
                       ("?" . google-colab-speed-key-help)))
      (keymap-set map (car binding)
                  (list 'menu-item "" (cdr binding) :filter #'google-colab--speed-cell-key)))
    (keymap-set map "S-<left>" '(menu-item "" google-colab-promote-section :filter google-colab--speed-section-key))
    (keymap-set map "S-<right>" '(menu-item "" google-colab-demote-section :filter google-colab--speed-section-key))
    (dolist (key '("<backtab>" "S-<tab>"))
      (keymap-set map key
                  '(menu-item "" google-colab-toggle-all-sections :filter google-colab-speed-folding-key)))
    map)
  "Optional speed keys for `google-colab-mode'.")

(dolist (key '("TAB" "<tab>"))
  (keymap-set google-colab-speed-key-map key
              '(menu-item "" google-colab-toggle-section :filter google-colab--tab-key)))

;;;###autoload
(define-minor-mode google-colab-mode
  "Enable Colab shortcuts, cell highlighting, and mode-line status."
  :keymap google-colab-mode-map
  (font-lock-remove-keywords nil google-colab--cell-keywords)
  (if google-colab-mode
      (progn
        (font-lock-add-keywords nil google-colab--cell-keywords 'append)
        (google-colab--refresh-section-guides)
        (add-hook 'before-change-functions #'google-colab--remember-section-levels nil t)
        (add-hook 'after-change-functions #'google-colab--refontify-text-cell t t))
    (remove-hook 'before-change-functions #'google-colab--remember-section-levels t)
    (remove-hook 'after-change-functions #'google-colab--refontify-text-cell t)
    (google-colab--clear-section-guides)
    (save-restriction
      (widen)
      (google-colab--clear-note-links (point-min) (point-max))
      (remove-from-invisibility-spec 'google-colab-note-link-markup)
      (remove-overlays (point-min) (point-max) 'google-colab-note-table t)
      (remove-overlays (point-min) (point-max) 'google-colab-note-image t)
      (remove-overlays (point-min) (point-max) 'google-colab-note-images-hidden t)
      (dolist (overlay (overlays-in (point-min) (point-max)))
        (cond
         ((overlay-get overlay 'google-colab-preview-folds)
          (google-colab--discard-section-preview overlay))
         ((memq (overlay-get overlay 'invisible) '(google-colab-section google-colab-code-cell))
          (google-colab--unfold-section overlay))))
      (remove-from-invisibility-spec '(google-colab-section . t))
      (remove-from-invisibility-spec '(google-colab-code-cell . t))))
  (when font-lock-mode
    (font-lock-flush))
  ;; Give these shortcuts precedence over the general editing bindings.
  (setq-local minor-mode-overriding-map-alist
              (assq-delete-all 'google-colab-mode (copy-sequence minor-mode-overriding-map-alist)))
  (let ((entry '(:eval (google-colab--mode-line))))
    (setq-local mode-line-misc-info (remove entry mode-line-misc-info))
    (when google-colab-mode
      (push (cons 'google-colab-mode
                  (make-composed-keymap (list google-colab-mode-map google-colab-speed-key-map
                                              google-colab--wheel-scroll-map)))
            minor-mode-overriding-map-alist)
      (push entry mode-line-misc-info)
      (if google-colab--mode-line-timer
          (google-colab--refresh-session-info (google-colab--session-name))
        (setq google-colab--mode-line-timer (run-at-time 0 60 #'google-colab--refresh-mode-line)))))
  (unless (or google-colab-mode (google-colab--mode-line-sessions))
    (google-colab--refresh-mode-line)))

(defun google-colab--session-command (command pending done &optional arguments)
  "Run session COMMAND with ARGUMENTS and report PENDING and DONE in the echo area."
  (process-send-eof
   (google-colab--run
    command arguments pending
    (lambda (status output)
      (let ((output (string-trim output)))
        (cond ((not (zerop status)) (message "Colab %s failed (exit %d)\n%s" command status output))
              ((string-empty-p output) (message "%s" done))
              (t (message "%s" output))))))))

(defun google-colab-start-session (&optional gpu)
  "Start a CPU session, or prompt for a GPU model with a prefix argument.
If the CLI requests initial authentication, sign in from a terminal."
  (interactive (list (when current-prefix-arg (read-string "Colab GPU model: " "T4"))))
  (google-colab--session-command "new" "Starting Colab session…" "Colab session started"
                                 (when gpu (list "--gpu" gpu))))

(defun google-colab-restart-session ()
  "Restart the session's Python kernel and keep the runtime and its files.
Clear cell status badges after a successful restart."
  (interactive)
  (google-colab--session-command "restart-kernel" "Restarting Colab kernel…" "Colab kernel restarted"))

(defun google-colab-shutdown-session ()
  "Cancel running and queued cells, then stop and release the Colab runtime.
Clear the session's cell status badges after a successful shutdown."
  (interactive)
  (google-colab--session-command "stop" "Stopping Colab session…" "Colab session stopped"))

(defun google-colab--finish-queue-prerequisite (session success)
  "Resume queued runs for SESSION on SUCCESS or discard them on failure."
  (when (gethash session google-colab--queues)
    (if success
        (condition-case err
            (google-colab--run-next session)
          ((error quit) (message "Colab queue stopped: %s" (error-message-string err))))
      (google-colab--discard-queue session)
      (message "Colab queued runs cleared (%s)" session))))

(defun google-colab--drive-mount-succeeded-p (process output-start)
  "Check the Drive mount exit status and terminal output from OUTPUT-START."
  (and (eq (process-status process) 'exit)
       (zerop (process-exit-status process))
       (marker-buffer output-start)
       ;; The CLI can exit zero after a kernel error.
       (with-current-buffer (marker-buffer output-start)
         (save-excursion
           (goto-char output-start)
           (re-search-forward
            "^\\(?:Mounted at /content/drive$\\|Drive already mounted at /content/drive;\\)" nil t)))))

;;;###autoload
(defun google-colab-drivemount ()
  "Mount Google Drive at /content/drive in the current Colab session.
Follow the authorization prompts in the terminal that opens.
Cells queued during the mount run once it succeeds."
  (interactive)
  (let ((session (google-colab--session-name))
        (cli (or (executable-find "colab") (user-error "Colab is not available in exec-path"))))
    (google-colab--ensure-idle session)
    (require 'term)
    (let* ((buffer (make-term (google-colab--process-name session) cli nil "drivemount" "-s" session))
           (process (get-buffer-process buffer))
           (output-start (copy-marker (process-mark process))))
      (process-put process 'google-colab-command "drivemount")
      (add-function :around (process-sentinel process)
                    (lambda (sentinel proc event)
                      (if (memq (process-status proc) '(exit signal))
                          (let ((success (google-colab--drive-mount-succeeded-p proc output-start)))
                            (unwind-protect
                                (funcall sentinel proc event)
                              (set-marker output-start nil)
                              (google-colab--finish-queue-prerequisite session success)
                              (force-mode-line-update t)))
                        (funcall sentinel proc event))))
      (with-current-buffer buffer
        (term-char-mode))
      (pop-to-buffer buffer)
      (force-mode-line-update t))))

;;;###autoload
(defun google-colab-auth ()
  "Authenticate the current Colab session for Google Cloud services.
Sign in in the browser, then enter the code in the Emacs minibuffer.
Cells queued during sign-in run once it succeeds."
  (interactive)
  (let ((session (google-colab--session-name)))
    (when (gethash session google-colab--pending-auth)
      (user-error "Google Cloud sign-in is already pending.  Use M-x google-colab-interrupt to cancel it"))
    (google-colab--ensure-idle session)
    (unless (require 'websocket nil t)
      (user-error "Install the Emacs websocket package to use Colab authentication"))
    (google-colab--authenticate session)))

(defun google-colab--jupyter-message (connection channel type content &optional parent)
  "Encode a Jupyter message of TYPE for CONNECTION and CHANNEL.
Include CONTENT and the optional PARENT header."
  (json-serialize
   `((header . ((msg_id . ,(format "%s-%s" connection (random)))
                (username . "emacs") (session . ,connection) (msg_type . ,type) (version . "5.3")
                (date . ,(format-time-string "%Y-%m-%dT%H:%M:%SZ" nil t))))
     (channel . ,channel) (parent_header . ,(or parent (make-hash-table)))
     (metadata . ,(make-hash-table)) (content . ,content) (buffers . []))))

(defun google-colab--authenticate (session)
  "Run the Google Cloud authorization flow on SESSION."
  (pcase-let* ((`(,endpoint ,token) (google-colab--kernel-connection session))
               (connection (format "%x-%x" (emacs-pid) (random)))
               (address (concat "wss" (string-remove-prefix "https" (string-remove-suffix "/interrupt" endpoint))
                                "/channels?session_id=" connection
                                "&colab-runtime-proxy-token=" (url-hexify-string token)))
               (request (google-colab--jupyter-message
                         connection "shell" "execute_request"
                         `((code . "import os\nos.environ['USE_AUTH_EPHEM'] = '0'\nfrom google.colab import auth\nauth.authenticate_user()")
                           (silent . :false) (store_history . :false) (allow_stdin . t)
                           (user_expressions . ,(make-hash-table)) (stop_on_error . t))))
               (request-id (gethash "msg_id" (gethash "header" (json-parse-string request))))
               (timer nil)
               (active-socket nil)
               (cancelling nil)
               (finished nil))
    (cl-labels
        ((finish (socket result &optional state)
           (unless finished
             (setq finished t)
             (when timer (cancel-timer timer))
             (remhash session google-colab--pending-auth)
             (puthash session (or state 'failed) google-colab--auth-results)
             (when socket (websocket-close socket))
             (force-mode-line-update t)
             (message "%s (%s)" result session)
             (google-colab--finish-queue-prerequisite session (eq state 'success))))
         (cancel ()
           (unless (or finished cancelling)
             (setq cancelling t)
             (if (not active-socket)
                 (message "Cancelling Google Cloud authentication before execution…")
               (message "Cancelling Google Cloud authentication…")
               (google-colab--request-interrupt
                endpoint token
                (lambda (status)
                  (unless finished
                    (if (and (integerp status) (<= 200 status 299))
                        (progn
                          (when timer (cancel-timer timer))
                          (setq timer (run-at-time 10 nil #'finish active-socket "Colab did not confirm cancellation")))
                      (setq cancelling nil)
                      (message "Could not cancel Google Cloud authentication (%s)" status))))))))
         (prompt (socket url header)
           (unless (or finished cancelling)
             (condition-case nil
                 (progn
                   (browse-url url)
                   (let ((code (read-passwd "Google Cloud authorization code: ")))
                     (unless finished
                       (websocket-send-text socket (google-colab--jupyter-message
                                                    connection "stdin" "input_reply"
                                                    `((value . ,(string-trim code))) header))
                       (message "Waiting for Colab to confirm Google Cloud authentication…"))))
               (quit (cancel))
               (error (finish socket "Could not complete the Google Cloud sign-in prompt"))))))
      (puthash session #'cancel google-colab--pending-auth)
      (force-mode-line-update t)
      (message "Starting Google Cloud authentication (%s)…" session)
      (condition-case nil
          (let ((socket
                 (websocket-open
                  address :nowait t
                  :custom-header-alist `(("X-Colab-Runtime-Proxy-Token" . ,token)
                                         ("X-Colab-Client-Agent" . "colab-cli"))
                  :on-open (lambda (socket)
                             (setq active-socket socket)
                             (if cancelling
                                 (finish socket "Google Cloud authentication cancelled" 'cancelled)
                               (websocket-send-text socket request)))
                  :on-message
                  (lambda (socket frame)
                    (when-let* ((event (ignore-errors (json-parse-string (websocket-frame-text frame))))
                                ((hash-table-p event))
                                (parent (gethash "parent_header" event))
                                ((and (hash-table-p parent) (equal request-id (gethash "msg_id" parent)))))
                      (let ((header (gethash "header" event))
                            (content (gethash "content" event)))
                        (pcase (gethash "msg_type" header)
                          ("input_request"
                           (let ((text (gethash "prompt" content)))
                             (if (and (stringp text)
                                      (string-match "https://accounts\\.google\\.com/[^ \t\r\n]+" text))
                                 (run-at-time 0 nil #'prompt socket (match-string 0 text) header)
                               (finish socket "Colab returned an unexpected authorization prompt"))))
                          ("execute_reply"
                           (cond (cancelling (finish socket "Google Cloud authentication cancelled" 'cancelled))
                                 ((equal "ok" (gethash "status" content))
                                  (finish socket "Google Cloud authentication completed" 'success))
                                 (t (finish socket (format "Google Cloud authentication failed: %s"
                                                           (or (gethash "ename" content) "kernel error"))))))))))
                  :on-close (lambda (_socket) (finish nil "Colab authentication connection closed"))
                  :on-error (lambda (socket _callback _error)
                              (finish socket "Colab authentication connection failed")))))
            (unless finished
              (setq timer (run-at-time 600 nil #'finish socket "Google Cloud authentication timed out"))))
        (error (finish nil "Could not connect to the Colab kernel for authentication"))))))

(defun google-colab-session-status ()
  "Show the current Colab session's status in the echo area."
  (interactive)
  (google-colab--session-command "status" "Checking Colab session…" "Colab session status unavailable"))

;;;###autoload
(defun google-colab-list-sessions ()
  "Run `colab sessions' and display active sessions in a read-only buffer."
  (interactive)
  (unless (executable-find "colab")
    (user-error "Colab is not available in exec-path"))
  (message "Checking Colab sessions…")
  (google-colab--query
   "google-colab-list-sessions" '("sessions")
   (lambda (available output)
     (let ((buffer (get-buffer-create "*Colab Sessions*"))
           (output (string-trim output)))
       (with-current-buffer buffer
         (let ((inhibit-read-only t))
           (erase-buffer)
           (unless available (insert "Could not list Colab sessions.\n"))
           (unless (string-empty-p output) (insert output "\n"))
           (when (and available (string-empty-p output))
             (insert "No active Colab sessions.\n"))
           (goto-char (point-min)))
         (special-mode))
       (display-buffer buffer)))))

(defun google-colab-show-session-name ()
  "Show this buffer's Colab session name in the echo area."
  (interactive)
  (message "Colab session: %s" (google-colab--session-name)))

(defun google-colab-use-session (name)
  "Use session NAME in the current buffer.
An empty name restores the file-specific session."
  (interactive (list (read-string "Colab session (empty for this file): " google-colab-session-name)))
  (setq-local google-colab-session-name (unless (string-empty-p name) name))
  (when google-colab-mode
    (google-colab--refresh-session-info (google-colab--session-name))
    (force-mode-line-update))
  (message "Colab session for this buffer: %s" (google-colab--session-name)))

(provide 'google-colab)
;;; google-colab.el ends here
