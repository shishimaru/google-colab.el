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
(require 'mwheel)
(require 'seq)
(require 'subr-x)
(require 'url-http)

(declare-function make-term "term" (name program &optional startfile &rest switches))
(declare-function helm-comp-read "ext:helm-mode" (prompt collection &rest args))
(declare-function term-char-mode "term" ())
(declare-function websocket-open "websocket" (url &rest options))
(declare-function websocket-send-text "websocket" (websocket text))
(declare-function websocket-frame-text "websocket" (frame))
(declare-function websocket-close "websocket" (websocket))

(defgroup google-colab nil
  "Run Python cells in a Google Colab session."
  :group 'tools)

(defface google-colab-output-face
  '((((class color) (background dark)) :background "gray20" :foreground "gainsboro" :extend t)
    (((class color) (background light)) :background "gray90" :foreground "gray15" :extend t)
    (t :extend t))
  "Face for inline Colab cell output."
  :group 'google-colab)

(defface google-colab-cell-separator-face
  '((((class color) (background dark)) :background "#203b65" :foreground "gainsboro" :extend t)
    (((class color) (background light)) :background "gray90" :extend t)
    (t :weight bold :extend t))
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
  '((((class color) (background dark)) :background "#121b2a" :foreground "gainsboro" :extend t)
    (((class color) (background light)) :background "#e8f0ff" :extend t)
    (t :extend t))
  "Face for Colab text cells that define sections."
  :group 'google-colab)

(defface google-colab-preview-guide-face
  '((t :foreground "gray30"))
  "Face for the vertical guide beside cells in a section preview."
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
(defvar google-colab--output-map)
(defvar google-colab--long-output-map)
(defvar google-colab-mode)
(defvar-local google-colab--automatic-session nil)
(defvar-local google-colab--section-levels-before-change nil)

(defconst google-colab--cell-marker "^#[ \t]*%%\\(?:[ \t]\\|$\\)")
(defconst google-colab--section-heading-regexp "\\(#+\\)[ \t]+\\([^ \t\n].*\\)$")
(defconst google-colab--directive "^#[ \t]*\\(?:![ \t]*\\([^ \t\n].*\\)\\|%%time[ \t]*\\)$")
(defconst google-colab--output-properties '(google-colab-output my-colab-output my-colab-plot))
(defconst google-colab--output-visible-lines 20
  "Number of lines shown at once for long inline output.")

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

(defun google-colab--find-cell-marker (&optional backward limit skip-folded)
  "Find a cell marker up to LIMIT, searching BACKWARD when non-nil.
With SKIP-FOLDED non-nil, skip markers inside folded Colab sections."
  (let ((search (if backward #'re-search-backward #'re-search-forward))
        marker)
    (while (and (not marker) (funcall search google-colab--cell-marker limit t))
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
    (looking-at google-colab--cell-marker)
    (goto-char (match-end 0))
    (let* ((end (min limit (line-beginning-position 2)))
           (title-beg (progn (skip-chars-forward " \t" (line-end-position)) (point)))
           (title-end (min limit (save-excursion
                                   (end-of-line)
                                   (skip-chars-backward " \t\r" title-beg)
                                   (point)))))
      (goto-char end)
      (set-match-data (if (< title-beg title-end)
                          (google-colab--title-match-data (1+ (google-colab--section-level-before start))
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

(defun google-colab--section-heading (bounds)
  "Return the level, title and text end for a section cell at BOUNDS."
  (save-excursion
    (goto-char (car bounds))
    (when (looking-at-p "^#[ \t]*%%[ \t]*$")
      (forward-line 1)
      (let ((end (cdr bounds)))
        (skip-chars-forward " \t\n\r" end)
        (when (and (< (point) end)
                   (bolp)
                   (not (looking-at-p google-colab--directive))
                   (looking-at google-colab--section-heading-regexp))
          (let ((level (length (match-string 1)))
                (title (string-trim (match-string-no-properties 2)))
                (text-end (match-end 0)))
            (goto-char text-end)
            (skip-chars-forward " \t\n\r" end)
            (while (and (< (point) end) (looking-at-p "#")
                        (not (looking-at-p google-colab--directive)))
              (end-of-line)
              (setq text-end (point))
              (skip-chars-forward " \t\n\r" end))
            (when (= (point) end)
              (list level title text-end))))))))

(defun google-colab--text-cell-bounds ()
  "Return the bounds of the section heading cell at point, if any."
  (save-excursion
    (goto-char (google-colab--cell-start))
    (when (looking-at-p "^#[ \t]*%%[ \t]*$")
      (let ((bounds (google-colab--cell-bounds)))
        (when (google-colab--section-heading bounds)
          bounds)))))

(defun google-colab--section-level-before (position)
  "Return the preceding section's level before POSITION, or zero."
  (save-excursion
    (goto-char position)
    (let ((end position)
          marker heading)
      (while (and (not heading) (setq marker (google-colab--find-cell-marker t)))
        (setq heading (google-colab--section-heading (cons marker end))
              end marker))
      (or (car heading) 0))))

(defun google-colab--title-match-data (level beg end title-beg title-end)
  "Return fontification matches for a LEVEL title from TITLE-BEG to TITLE-END.
BEG and END delimit the whole span."
  (pcase level
    (1 (list beg end title-beg title-end))
    (2 (list beg end nil nil title-beg title-end))
    ((or 3 4) (list beg end nil nil nil nil title-beg title-end))
    (_ (list beg end))))

(defun google-colab--text-cell-match-data (body-start beg end)
  "Return matches for the text cell between BEG and END.
Search for its title from BODY-START."
  (save-excursion
    (goto-char body-start)
    (skip-chars-forward " \t\n\r" end)
    (or (when (and (< (point) end) (looking-at google-colab--section-heading-regexp))
          (let* ((level (length (match-string 1)))
                 (title-beg (max beg (match-beginning 2)))
                 (title-end (min end (+ (match-beginning 2)
                                        (length (string-trim-right (match-string-no-properties 2)))))))
            (when (< title-beg title-end)
              (google-colab--title-match-data level beg end title-beg title-end))))
        (list beg end))))

(defun google-colab--font-lock-text-cell (limit)
  "Match the next portion of a text cell body up to LIMIT."
  (let ((start (point))
        bounds)
    (while (and (< (point) limit) (not bounds))
      (setq bounds (google-colab--text-cell-bounds))
      (unless bounds
        (end-of-line)
        (unless (and (< (point) limit) (google-colab--find-cell-marker nil limit))
          (goto-char limit))))
    (when bounds
      (let* ((marker (car bounds))
             (body-start (save-excursion (goto-char marker) (line-beginning-position 2)))
             (beg (max start body-start))
             (end (min limit (cdr bounds))))
        (put-text-property (max start marker) end 'font-lock-multiline t)
        (goto-char end)
        (when (< beg end)
          (set-match-data (google-colab--text-cell-match-data body-start beg end))
          t)))))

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

(defun google-colab--cell-state-at (start &optional completed)
  "Return the state of the cell at START, or its last result if COMPLETED."
  (when-let ((badge (google-colab--status-overlay-at start)))
    (let ((state (overlay-get badge 'google-colab-cell-state)))
      (if (and completed (eq state 'running))
          (overlay-get badge 'google-colab-cell-previous-state)
        state))))

(defun google-colab--cell-has-body-p (bounds)
  "Return non-nil if the cell at BOUNDS has any nonblank body text."
  (save-excursion
    (goto-char (car bounds))
    (when (looking-at-p google-colab--cell-marker)
      (forward-line 1))
    (skip-chars-forward " \t\n\r\f\v" (cdr bounds))
    (< (point) (cdr bounds))))

(defun google-colab--section-run-state (start level)
  "Summarize execution results from START until the next heading at LEVEL or above."
  (save-excursion
    (goto-char start)
    (let (seen incomplete failed done)
      (while (and (not (or failed done)) (< (point) (point-max)))
        (let* ((bounds (google-colab--cell-bounds))
               (heading (google-colab--section-heading bounds)))
          (cond
           (heading (setq done (<= (car heading) level)))
           ((google-colab--cell-has-body-p bounds)
            (setq seen t)
            (pcase (google-colab--cell-state-at (car bounds) t)
              ('failed (setq failed t))
              ('success nil)
              (_ (setq incomplete t)))))
          (goto-char (cdr bounds))))
      (cond (failed 'failed)
            ((and seen (not incomplete)) 'success)))))

(defun google-colab--separator-face-at (start)
  "Return the separator face for the cell or section at START."
  (save-excursion
    (save-restriction
      (widen)
      (save-match-data
        (goto-char start)
        (google-colab--separator-face
         (or (google-colab--cell-state-at start)
             (when-let* ((bounds (google-colab--cell-bounds))
                         (heading (google-colab--section-heading bounds)))
               (google-colab--section-run-state (cdr bounds) (car heading)))))))))

(defconst google-colab--cell-keywords
  '((google-colab--font-lock-separator
     (0 (google-colab--separator-face-at (match-beginning 0)) prepend)
     (1 'google-colab-top-level-text-cell-face prepend t)
     (2 'google-colab-subsection-text-cell-face prepend t)
     (3 'google-colab-deep-section-title-face prepend t))
    (google-colab--font-lock-text-cell
     (0 'google-colab-text-cell-face prepend)
     (1 'google-colab-top-level-text-cell-face prepend t)
     (2 'google-colab-subsection-text-cell-face prepend t)
     (3 'google-colab-deep-section-title-face prepend t))))

(defun google-colab--section-levels-in-change (beg end)
  "Return the section marker positions and levels touched by BEG through END."
  (save-excursion
    (goto-char (max (point-min) (1- beg)))
    (let ((bounds (google-colab--cell-bounds))
          levels)
      (while bounds
        (when-let ((heading (google-colab--section-heading bounds)))
          (push (cons (car bounds) (car heading)) levels))
        (setq bounds (when (and (<= (cdr bounds) end) (< (cdr bounds) (point-max)))
                       (goto-char (cdr bounds))
                       (google-colab--cell-bounds))))
      levels)))

(defun google-colab--remember-section-levels (beg end)
  "Record the section levels affected by an edit between BEG and END."
  (when font-lock-mode
    (save-match-data
      (setq google-colab--section-levels-before-change (google-colab--section-levels-in-change beg end)))))

(defun google-colab--refontify-text-cell (beg end _old-length)
  "Refresh text cells near the edit between BEG and END."
  (when font-lock-mode
    (save-match-data
      (unless (equal google-colab--section-levels-before-change (google-colab--section-levels-in-change beg end))
        (font-lock-flush beg (point-max)))
      (save-excursion
        ;; Editing a separator can turn the preceding cell into a heading.
        (goto-char (max (point-min) (1- beg)))
        (let ((bounds (google-colab--text-cell-bounds)))
          (when bounds
            (font-lock-flush (car bounds) (cdr bounds)))
          (unless (and bounds (< end (cdr bounds)))
            (goto-char end)
            (when-let ((bounds (google-colab--text-cell-bounds)))
              (font-lock-flush (car bounds) (cdr bounds)))))))))

(defun google-colab--sections (&optional include-named-cells)
  "Return section entries in buffer order, with each cell's start position.
When INCLUDE-NAMED-CELLS is non-nil, also include titled code cells with nil level."
  (save-excursion
    (goto-char (point-min))
    (let (sections)
      (while (< (point) (point-max))
        (let* ((bounds (google-colab--cell-bounds))
               (heading (google-colab--section-heading bounds)))
          (cond
           (heading (push (cons (car bounds) heading) sections))
           ((and include-named-cells (looking-at google-colab--cell-marker))
            (let ((title (string-trim (buffer-substring-no-properties (match-end 0) (line-end-position)))))
              (unless (string-empty-p title)
                (push (list (car bounds) nil title nil) sections)))))
          (goto-char (cdr bounds))))
      (nreverse sections))))

(defun google-colab--section-index ()
  "Return an Imenu index of sections and named cells in outline order."
  (let ((used (make-hash-table :test 'equal))
        (origin (point))
        parents entries current)
    (dolist (section (google-colab--sections t))
      (pcase-let ((`(,start ,level ,title ,_) section))
        (when level
          (while (and parents (>= (car parents) level))
            (pop parents)))
        (let* ((label (concat (make-string (* 2 (length parents)) ?\s) title))
               (name label))
          (while (gethash name used)
            (setq name (format "%s [%d]" label (cl-incf (gethash label used)))))
          (puthash name 1 used)
          (push (cons name (copy-marker start)) entries))
        (when level
          (push level parents)
          (when (<= start origin)
            (setq current (caar entries))))))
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
Start with the section containing point selected.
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

(defun google-colab--navigate-section (direction)
  "Go from the current cell or section in DIRECTION: up, next or previous."
  (let* ((start (google-colab--cell-start))
         (forward (eq direction 'next))
         (sections (google-colab--sections forward))
         previous)
    (while (and sections (<= (caar sections) start))
      (let ((entry (pop sections)))
        (when (nth 1 entry)
          (push entry previous))))
    (let* ((current (pop previous))
           (level (nth 1 current))
           (parent (eq direction 'up))
           (next-cell (and forward (or (not current) (< (car current) start))
                           (not (nth 1 (car sections)))
                           (car sections)))
           (target (or next-cell
                       (cond
                        ((not current) (and forward (seq-find (lambda (entry) (nth 1 entry)) sections)))
                        ((and (not forward) (< (car current) start)) current)
                        (t (seq-find (lambda (section)
                                       (when-let ((other-level (nth 1 section)))
                                         (if parent (< other-level level) (<= other-level level))))
                                     (if forward sections previous)))))))
      (unless (and target (or next-cell (not level) parent (= (nth 1 target) level)))
        (user-error (pcase direction
                      ('up "No parent Colab section")
                      ('next "No next Colab section at this level")
                      ('previous "No previous Colab section at this level"))))
      (google-colab--goto-section (nth 2 target) (car target)))))

(defun google-colab-up-section ()
  "Go to the enclosing section from a code cell, or to a section's parent."
  (interactive)
  (google-colab--navigate-section 'up))

(defun google-colab-next-sibling-section ()
  "Go to the next named code cell before the next heading, or a sibling section.
From a section heading, go to its next sibling."
  (interactive)
  (google-colab--navigate-section 'next))

(defun google-colab-previous-sibling-section ()
  "Go to the enclosing section from a code cell.
From a section heading, go to the previous sibling at the same level."
  (interactive)
  (google-colab--navigate-section 'previous))

(defun google-colab--open-section-on-edit (overlay after &rest _)
  "Remove the fold covered by OVERLAY before editing its text."
  (unless after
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
    (when-let ((guide (overlay-get overlay 'google-colab-preview-guide)))
      (delete-overlay guide))
    (mapc #'delete-overlay (overlay-get overlay 'google-colab-preview-guides))
    (delete-overlay overlay)
    (mapc #'google-colab--unfold-section folds)))

(defun google-colab--section-title-end (marker limit)
  "Return the end of the section title line after MARKER, searching up to LIMIT."
  (save-excursion
    (goto-char marker)
    (forward-line 1)
    (skip-chars-forward " \t\n\r" limit)
    (line-end-position)))

(defun google-colab--fold-section (start next)
  "Fold the section whose text ends at START up to NEXT or the buffer end."
  (let ((end (if next (1- (car next)) (point-max)))
        (marker (save-excursion (goto-char start) (google-colab--cell-start))))
    (dolist (overlay (overlays-in marker end))
      (when (overlay-get overlay 'google-colab-preview-folds)
        (google-colab--discard-section-preview overlay)))
    (google-colab--fold-region (google-colab--section-title-end marker start) end 'google-colab-section)))

(defun google-colab--section-fold-at (start)
  "Return the fold for the section whose text ends at START, if any."
  (let* ((marker (save-excursion (goto-char start) (google-colab--cell-start)))
         (title-end (google-colab--section-title-end marker start)))
    (or (seq-find (lambda (overlay)
                   (and (= title-end (overlay-start overlay))
                        (eq (overlay-get overlay 'invisible) 'google-colab-section)))
                 (overlays-at title-end))
        (seq-find (lambda (overlay)
                    (and (= start (overlay-start overlay))
                         (eq (overlay-get overlay 'invisible) 'google-colab-section)))
                  (overlays-at start)))))

(defun google-colab--folded-section-end (heading)
  "Return the position after the folded section for HEADING, if folded."
  (when-let* ((start (nth 2 heading))
              (fold (google-colab--section-fold-at start)))
    (min (point-max) (1+ (overlay-end fold)))))

(defun google-colab--fold-cell-body (bounds &optional heading)
  "Fold the body at BOUNDS, leaving the marker and any HEADING title visible."
  (save-excursion
    (goto-char (car bounds))
    (let ((start (if heading
                     (google-colab--section-title-end (car bounds) (nth 2 heading))
                   (line-end-position)))
          (end (cdr bounds)))
      (google-colab--fold-region start (if (< end (point-max)) (1- end) end)
                                 'google-colab-code-cell))))

(defun google-colab--preview-guide (start end depth)
  "Make a guide from START to END at outline DEPTH."
  (when (< start end)
    (let ((guide (make-overlay start end nil t nil)))
      (overlay-put guide 'line-prefix
                   (propertize (apply #'concat (make-list depth "│ ")) 'face 'google-colab-preview-guide-face))
      (overlay-put guide 'priority (cons nil depth))
      guide)))

(defun google-colab--preview-guides (start end headings)
  "Make guides from START to END for ordered subsection HEADINGS."
  (let ((guides (list (google-colab--preview-guide start end 1))) stack)
    (dolist (heading headings)
      (pcase-let ((`(,marker ,level ,body) heading))
        (while (and stack (>= (caar stack) level))
          (let ((guide (cdr (pop stack))))
            (move-overlay guide (overlay-start guide) marker)))
        (when-let ((guide (google-colab--preview-guide body end (+ 2 (length stack)))))
          (push (cons level guide) stack)
          (push guide guides))))
    (delq nil guides)))

(defun google-colab--preview-section (start fold)
  "Replace section FOLD at START with a view of separators and titles only."
  (save-excursion
    (let ((end (min (point-max) (1+ (overlay-end fold))))
          (children (save-excursion (goto-char start) (cdr (google-colab--cell-bounds))))
          folds headings)
      (dolist (overlay (overlays-in start end))
        (when-let* ((position (overlay-start overlay))
                    ((<= start position))
                    ((< position end)))
          (cond
           ((overlay-get overlay 'google-colab-preview-folds)
            (google-colab--discard-section-preview overlay))
           ((memq (overlay-get overlay 'invisible) '(google-colab-section google-colab-code-cell))
            (google-colab--unfold-section overlay)))))
      (goto-char start)
      (while (< (point) end)
        (let* ((bounds (google-colab--cell-bounds))
               (heading (google-colab--section-heading bounds)))
          (when (and heading (< start (car bounds)))
            (push (list (car bounds) (car heading) (cdr bounds)) headings))
          (when-let ((body-fold (google-colab--fold-cell-body bounds heading)))
            (push body-fold folds))
          (goto-char (cdr bounds))))
      (when folds
        (goto-char start)
        (let ((preview (make-overlay start (line-end-position) nil t nil)))
          (overlay-put preview 'google-colab-preview-guides (google-colab--preview-guides children end (nreverse headings)))
          (overlay-put preview 'google-colab-preview-folds (cons t folds))
          (overlay-put preview 'evaporate t)
          (overlay-put preview 'modification-hooks '(google-colab--open-section-on-edit)))))))

(defun google-colab--cycle-section (bounds)
  "Cycle the section at BOUNDS through folded, preview, and expanded."
  (let* ((start (car bounds))
         (preview (seq-find (lambda (overlay) (overlay-get overlay 'google-colab-preview-folds))
                            (overlays-at start)))
         (fold (google-colab--section-fold-at (nth 2 (google-colab--section-heading bounds)))))
    (cond (preview (google-colab--discard-section-preview preview))
          (fold (google-colab--preview-section start fold))
          (t (google-colab-toggle-section)))))

(defun google-colab-toggle-section ()
  "Fold or unfold the Colab section containing point, including subsections."
  (interactive)
  (let ((sections (google-colab--sections))
        section)
    (while (and sections (<= (caar sections) (point)))
      (setq section (pop sections)))
    (unless section (user-error "No Colab section at point"))
    (pcase-let* ((`(,_ ,level ,_ ,start) section)
                 (next (seq-find (lambda (entry) (<= (nth 1 entry) level)) sections))
                 (fold (google-colab--section-fold-at start)))
      (if fold
          (google-colab--unfold-section fold)
        (when-let ((new-fold (google-colab--fold-section start next)))
          (goto-char (overlay-start new-fold)))))))

(defun google-colab-toggle-all-sections ()
  "Fold all Colab sections, or unfold them if all are already folded."
  (interactive)
  (let ((sections (google-colab--sections))
        folded)
    (unless sections (user-error "No Colab sections in this buffer"))
    (while sections
      (pcase-let ((`(,marker ,level ,_ ,start) (pop sections)))
        (while (and sections (> (nth 1 (car sections)) level))
          (pop sections))
        (unless (google-colab--section-fold-at start)
          (when-let ((fold (google-colab--fold-section start (car sections))))
            (setq folded t)
            (when (and (<= start (point)) (< (point) (overlay-end fold)))
              (goto-char marker))))))
    (unless folded
      (dolist (overlay (overlays-in (point-min) (point-max)))
        (when (eq (overlay-get overlay 'invisible) 'google-colab-section)
          (google-colab--unfold-section overlay))))))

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
When KEEP-FOLDS is non-nil, move section folds within the blocks."
  ;; Leave the separator and any final newline in place.
  (let* ((right-end (if (eq (char-before end) ?\n) (1- end) end))
         (new-middle (+ start (- right-end middle) 1))
         (buffer-end (and keep-folds (save-restriction (widen) (point-max))))
         (new-position (lambda (position)
                         (+ position (if (< position middle) (- new-middle start) (- start middle)))))
         (cursor (funcall new-position (min (point) right-end)))
         (process (google-colab--execution))
         (location (and process (process-get process 'google-colab-location)))
         (pending (and location (eq (marker-buffer location) (current-buffer)) (marker-position location)))
         results)
    (dolist (overlay (overlays-in start end))
      (let ((from (overlay-start overlay))
            (to (overlay-end overlay)))
        (cond
         ((or (overlay-get overlay 'google-colab-cell-status)
              (seq-some (lambda (property) (overlay-get overlay property)) google-colab--output-properties))
          (push (list overlay (funcall new-position from) (funcall new-position to)) results))
         ((and keep-folds (eq (overlay-get overlay 'invisible) 'google-colab-section)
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
    (google-colab--refresh-output-range start end)
    (when (and pending (<= start pending end))
      (set-marker location (cond ((= pending start) start)
                                 ((= pending middle) end)
                                 ((= pending end) new-middle)
                                 (t (funcall new-position pending)))))
    (goto-char cursor)))

(defun google-colab--move-cell (backward)
  "Move the current or selected marked cells, moving BACKWARD if non-nil."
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
      (when selected (goto-char start))
      (google-colab--transpose-cells left middle right)
      (when selected
        (if point-after-mark
            (progn (set-mark (point)) (goto-char moved-end))
          (set-mark moved-end))
        (activate-mark)))))

(defun google-colab--move-folded-section (backward)
  "Move a folded heading's section among its siblings, BACKWARD if non-nil.
Return non-nil if a folded section was moved."
  (unless (use-region-p)
    (let ((bounds (google-colab--cell-bounds)))
      (when-let* ((heading (google-colab--section-heading bounds))
                  (fold (google-colab--section-fold-at (nth 2 heading))))
        (let* ((start (car bounds))
               (level (car heading))
               (sections (seq-filter (lambda (section) (<= (nth 1 section) level))
                                     (save-restriction (widen) (google-colab--sections))))
               previous)
          (while (and sections (< (caar sections) start))
            (setq previous (pop sections)))
          (unless (eql (caar sections) start)
            (user-error "The folded section is outside the accessible buffer"))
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

(defun google-colab-move-cell-next (&optional include-folded-section)
  "Move the current or selected marked cells below the next cell.
With INCLUDE-FOLDED-SECTION non-nil, move a folded section after its next sibling."
  (interactive)
  (unless (and include-folded-section (google-colab--move-folded-section nil))
    (google-colab--move-cell nil)))

(defun google-colab-move-cell-previous (&optional include-folded-section)
  "Move the current or selected marked cells above the previous cell.
With INCLUDE-FOLDED-SECTION non-nil, move a folded section before its previous sibling."
  (interactive)
  (unless (and include-folded-section (google-colab--move-folded-section t))
    (google-colab--move-cell t)))

(defun google-colab--remove-output (start end)
  "Remove inline Colab overlays between START and END."
  (dolist (property google-colab--output-properties)
    (remove-overlays start end property t)))

(defun google-colab--remove-cell-display (start end)
  "Remove Colab output and cell status overlays between START and END."
  (google-colab--remove-output start end)
  (remove-overlays start end 'google-colab-cell-status t))

(defun google-colab--forget-last-cells (&optional start end)
  "Forget last runs in the current buffer, limited to START through END if set."
  (maphash (lambda (session location)
             (when (and (eq (marker-buffer location) (current-buffer))
                        (or (not start) (and (<= start location) (< location end))))
               (remhash session google-colab--last-cells)
               (force-mode-line-update t)))
           google-colab--last-cells))

(defun google-colab-delete-cell (&optional include-folded-section)
  "Delete the current Python cell and save its source in the kill ring.
With INCLUDE-FOLDED-SECTION non-nil, also delete the contents of a
folded section when its heading cell is current."
  (interactive)
  (barf-if-buffer-read-only)
  (let* ((bounds (google-colab--cell-bounds))
         (start (car bounds))
         (fold (when-let ((heading (and include-folded-section (google-colab--section-heading bounds))))
                 (google-colab--section-fold-at (nth 2 heading))))
         (end (if fold
                  (save-restriction
                    (widen)
                    ;; The fold leaves the newline before the next heading visible.
                    (min (point-max) (1+ (overlay-end fold))))
                (cdr bounds)))
         (process (google-colab--execution))
         (location (and process (process-get process 'google-colab-location))))
    (when (> end (point-max))
      (user-error "The folded section extends beyond the accessible buffer"))
    (when (and location (eq (marker-buffer location) (current-buffer))
               (< start location) (<= location end))
      (set-marker location nil))
    (google-colab--forget-last-cells start end)
    (google-colab--remove-cell-display start end)
    (kill-region start end)))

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

(defun google-colab--insert-cell-at (position body &optional pad)
  "Insert a cell with BODY at POSITION and leave point at the end of BODY.
With PAD non-nil, leave two blank lines around the inserted cell."
  (barf-if-buffer-read-only)
  (when (save-excursion (nth 3 (syntax-ppss position)))
    (user-error "Close the Python string before inserting a cell"))
  (google-colab--goto-section nil position)
  (let ((suffix (cond ((not pad) "\n")
                      ((string-empty-p body) "\n\n")
                      (t "\n\n\n")))
        (outputs (seq-filter (lambda (overlay) (overlay-get overlay 'google-colab-output-at-end))
                             (overlays-in position position))))
    (insert (concat (unless (bolp) "\n")
                    (when pad (google-colab--cell-leading-padding))
                    "# %%\n" body suffix))
    ;; An output at the old buffer end belongs to the preceding cell.
    (dolist (overlay outputs)
      (move-overlay overlay position position)
      (overlay-put overlay 'google-colab-output-at-end nil)
      (when-let ((display (or (overlay-get overlay 'google-colab-output-display)
                              (overlay-get overlay 'after-string))))
        (overlay-put overlay 'google-colab-output-display (string-remove-suffix "\n" display))
        (google-colab--refresh-output-visibility overlay)))
    (deactivate-mark)
    (backward-char (length suffix))))

(defun google-colab-insert-code-cell ()
  "Insert a blank code cell below the current cell with two blank lines of padding."
  (interactive)
  (google-colab--insert-cell-at (cdr (google-colab--cell-bounds)) "" t))

(defun google-colab-insert-text-cell (title &optional level)
  "Insert a text cell below the current cell with heading TITLE and padding.
With a numeric prefix argument, use LEVEL as the heading depth."
  (interactive (list (read-string "Colab section title: ") (prefix-numeric-value current-prefix-arg)))
  (setq title (string-trim title)
        level (or level 1))
  (unless (and (integerp level) (> level 0))
    (user-error "The section level must be a positive integer"))
  (unless (and (not (string-empty-p title)) (not (string-match-p "[\r\n]" title)))
    (user-error "Enter a nonempty section title on one line"))
  (let ((heading (concat (make-string level ?#) " " title)))
    (when (or (string-match-p google-colab--cell-marker heading)
              (string-match-p google-colab--directive heading))
      (user-error "The title would create a cell marker or Colab directive"))
    (google-colab--insert-cell-at (cdr (google-colab--cell-bounds)) (concat heading "\n# ") t)))

(defun google-colab-split-cell ()
  "Split the current Python cell at point and move into the new cell."
  (interactive)
  (barf-if-buffer-read-only)
  (when (or (nth 3 (syntax-ppss))
            (save-excursion
              (beginning-of-line)
              (looking-at google-colab--cell-marker)))
    (user-error "Place point outside strings and cell markers to split a Colab cell"))
  (pcase-let* ((`(,start . ,end) (google-colab--cell-bounds))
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
          (when (and location (eq (marker-buffer location) (current-buffer))
                     (< start location) (<= location limit))
            (set-marker location nil))
          (google-colab--clear-cell-output start limit)
          (remove-overlays start limit 'google-colab-cell-status t)
          (deactivate-mark))
      (set-marker limit nil))))

(defun google-colab-clear-output ()
  "Clear inline Colab results from the current buffer."
  (interactive)
  (save-restriction
    (widen)
    (google-colab--remove-output (point-min) (point-max))))

(defun google-colab--clear-cell-output (start end)
  "Clear inline output for the cell from START to END."
  (when (< start end)
    ;; Older overlays at a cell boundary belong to the preceding cell.
    (google-colab--remove-output (1+ start) end)
    (google-colab--remove-output end end)))

(defun google-colab-clear-cell-output ()
  "Clear the inline Colab result of the focused cell."
  (interactive)
  (let ((bounds (google-colab--cell-bounds)))
    (google-colab--clear-cell-output (car bounds) (cdr bounds))))

(defun google-colab--clear-result-at (end)
  "Clear the result for code ending at END and return its display position."
  (save-excursion
    (goto-char end)
    (google-colab--remove-output (point) (point))
    (when (and (bolp) (not (bobp)))
      (backward-char))
    (end-of-line)
    (google-colab--remove-output (point) (point))
    (point)))

(defun google-colab--align-cell-status (overlay after &rest _)
  "Align the status OVERLAY with its header AFTER insertion at its end."
  (when (and after (overlay-buffer overlay))
    (with-current-buffer (overlay-buffer overlay)
      (save-restriction
        (widen)
        (save-excursion
          (goto-char (overlay-start overlay))
          (if (and (bolp) (looking-at google-colab--cell-marker))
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
                 ('failed '("✗" google-colab-failed error "Last Colab run failed"))
                 ('interrupted '("■" google-colab-interrupted warning "Colab run ended after an interrupt request")))))
    (if fringe
        (propertize " " 'display (list 'left-fringe bitmap face) 'help-echo help)
      (let ((label (propertize (format " %s " symbol)
                              'face (list face separator-face) 'help-echo help)))
        (put-text-property 0 1 'cursor t label)
        label))))

(defun google-colab--refresh-cell-status (overlay)
  "Show the running, queued, or last completed status on OVERLAY."
  (let* ((last-state (or (overlay-get overlay 'google-colab-cell-state)
                         (overlay-get overlay 'google-colab-section-result)))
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
    (overlay-put overlay 'before-string (when fringe label))
    (overlay-put overlay 'after-string (unless fringe label))))

(defun google-colab--refresh-section-status (start body level session)
  "Refresh the heading at START for SESSION, with BODY at outline LEVEL."
  (let ((badge (google-colab--status-overlay-at start)))
    (unless (and badge (overlay-get badge 'google-colab-section-running))
      (let ((state (google-colab--section-run-state body level)))
        (when (or badge state)
          (setq badge (or badge (google-colab--cell-status-overlay start session)))
          (overlay-put badge 'google-colab-section-result state)
          (google-colab--refresh-cell-status badge))))))

(defun google-colab--refontify-separator (start session)
  "Refresh the separator at START and its enclosing section indicators for SESSION."
  (save-restriction
    (widen)
    (save-excursion
      (goto-char start)
      (when font-lock-mode
        (font-lock-flush start (line-beginning-position 2)))
      (if-let* ((bounds (google-colab--text-cell-bounds))
                (heading (google-colab--section-heading bounds)))
          (google-colab--refresh-section-status start (cdr bounds) (car heading) session)
        (let ((end start) (level most-positive-fixnum) marker)
          (while (and (> level 1) (setq marker (google-colab--find-cell-marker t)))
            (when-let ((heading (google-colab--section-heading (cons marker end))))
              (when (< (car heading) level)
                (setq level (car heading))
                (google-colab--refresh-section-status marker end level session)
                (when font-lock-mode
                  (font-lock-flush marker (line-beginning-position 2)))))
            (setq end marker)))))))

(defun google-colab--set-cell-status (overlay state)
  "Display execution STATE beside the cell header covered by OVERLAY."
  (when (and overlay (overlay-buffer overlay))
    (when (eq state 'running)
      (let ((previous (overlay-get overlay 'google-colab-cell-state)))
        (unless (eq previous 'running)
          (overlay-put overlay 'google-colab-cell-previous-state previous))))
    (overlay-put overlay 'google-colab-cell-state state)
    (google-colab--refresh-cell-status overlay)
    (with-current-buffer (overlay-buffer overlay)
      (google-colab--refontify-separator (overlay-start overlay)
                                       (overlay-get overlay 'google-colab-cell-session)))))

(defun google-colab--change-cell-queued (overlay change)
  "Adjust the pending run count on OVERLAY by CHANGE and update its label."
  (when (and overlay (overlay-buffer overlay))
    (let ((count (or (overlay-get overlay 'google-colab-cell-queued) 0)))
      (overlay-put overlay 'google-colab-cell-queued (+ count change))
      (google-colab--refresh-cell-status overlay))))

(defun google-colab--set-section-running (overlay running)
  "Show or clear the running indicator for a folded section on OVERLAY."
  (when (and overlay (overlay-buffer overlay)
             (not (eq running (overlay-get overlay 'google-colab-section-running))))
    (overlay-put overlay 'google-colab-section-running running)
    (google-colab--set-cell-status overlay (and running 'running))))

(defun google-colab--table-cells (row)
  "Split a serialized table ROW into cells, including empty cells."
  (let* ((row (concat " " (string-trim (string-replace "\t" " " row)) " "))
         (start 0)
         (pos 1)
         cells)
    (while (string-match "|" row pos)
      (setq pos (match-end 0))
      ;; Empty fields can share a space between two separators.
      (when (and (eq (aref row (- pos 2)) ?\s) (eq (aref row pos) ?\s))
        (push (string-trim (substring row start (1- pos))) cells)
        (setq start pos)))
    (nreverse (cons (string-trim (substring row start)) cells))))

(defun google-colab--format-table (rows)
  "Align table ROWS, keeping each row on one line."
  (let ((widths (make-list (length (car rows)) 0))
        aligned)
    (dolist (row rows)
      (setq widths (seq-mapn #'max widths (mapcar #'string-width row))))
    (dolist (row rows)
      (push (concat "| "
                    (mapconcat #'identity
                               (seq-mapn (lambda (cell column)
                                           (concat cell (make-string (- column (string-width cell)) ?\s)))
                                         row widths)
                               " | ")
                    " |")
            aligned)
      (when (eq row (car rows))
        (push (concat "|" (mapconcat (lambda (column) (make-string (+ column 2) ?-)) widths "+") "|") aligned)))
    (propertize (string-join (nreverse aligned) "\n") 'face 'fixed-pitch
                'google-colab-table (+ 1 (* 3 (length widths)) (apply #'+ widths)))))

(defun google-colab--table-continuation-p (fragment next terminal-width)
  "Return non-nil if NEXT looks like a Rich wrap after FRAGMENT.
TERMINAL-WIDTH is the padded width of the table's separator line."
  (and (> terminal-width 0)
       (= (string-width next) terminal-width)
       (string-match-p "[ \t]\\{2,\\}$" next)
       (= (length (google-colab--table-cells next)) 1)
       (string-match "[^ \t]+" next)
       (> (+ (string-width (match-string 0 next)) (string-width (string-trim-right fragment)))
          terminal-width)))

(defun google-colab--format-tables (output)
  "Align tables serialized by the Colab CLI within OUTPUT."
  (let ((rule "^---\\(?:|---\\)+[ \t]*$"))
    (if (not (string-match-p rule output))
        output
      (let ((lines (split-string output "\n")) formatted)
        (while lines
          (let ((line (pop lines)))
            (if (and (car lines) (string-match-p rule (car lines)))
                (let* ((separator (pop lines))
                       (columns (length (split-string separator "|")))
                       (terminal-width (string-width separator))
                       (rows (list (google-colab--table-cells line)))
                       (raw (list separator line)))
                  (while (and (car lines) (> (length (google-colab--table-cells (car lines))) 1)
                              (not (and (cadr lines) (string-match-p rule (cadr lines)))))
                    (let* ((fragment (car lines))
                           (row (string-trim fragment))
                           (cells (google-colab--table-cells row)))
                      (push (pop lines) raw)
                      ;; Rich may wrap a logical row before its final columns.
                      (while (and (car lines) (not (string-blank-p (car lines)))
                                  (not (and (cadr lines) (string-match-p rule (cadr lines))))
                                  (or (< (length cells) columns)
                                      (google-colab--table-continuation-p fragment (car lines) terminal-width)))
                        (setq fragment (car lines)
                              row (concat row " " (string-trim fragment))
                              cells (google-colab--table-cells row))
                        (push (pop lines) raw))
                      (push cells rows)))
                  (push (if (seq-every-p (lambda (row) (= (length row) columns)) rows)
                            (google-colab--format-table (nreverse rows))
                          (string-join (nreverse raw) "\n"))
                        formatted))
              (push line formatted))))
        (string-join (nreverse formatted) "\n")))))

(defun google-colab--table-line-view (line left width character-pixels)
  "Show WIDTH columns of a table LINE, starting at LEFT display columns.
Use CHARACTER-PIXELS to align the visible separators on graphical frames."
  (let* ((table-width (get-text-property 0 'google-colab-table line))
         (total (if (integerp table-width) table-width (string-width line)))
         (start (min left (max 0 (- total width))))
         (visible (copy-sequence (truncate-string-to-width line (min total (+ start width)) start ?\s))))
    (put-text-property 0 (length visible) 'face (get-text-property 0 'face line) visible)
    (when character-pixels
      (let ((pos 0))
        (while (string-match " +|" visible pos)
          (let* ((padding (match-beginning 0))
                 (edge (1- (match-end 0)))
                 (pixels (* character-pixels (string-width (substring visible 0 edge)))))
            (put-text-property padding edge 'display `(space :align-to (+ left (,pixels))) visible)
            (setq pos (1+ edge))))))
    visible))

(defun google-colab--output-at (position)
  "Return the inline output overlay and string index at mouse POSITION."
  (when-let* ((hit (posn-string position))
              (overlay (get-text-property (cdr hit) 'google-colab-output-overlay (car hit))))
    (and (overlay-buffer overlay) (cons overlay (cdr hit)))))

(defun google-colab--output-selection-at (position)
  "Return the closest inline output string boundary at mouse POSITION."
  (when-let ((hit (google-colab--output-at position)))
    (let ((x (car (posn-object-x-y position)))
          (width (car (posn-object-width-height position))))
      (when (and x width (> (* 2 x) width))
        (cl-incf (cdr hit))))
    hit))

(defun google-colab--select-output (event)
  "Select inline result text by dragging from mouse EVENT."
  (interactive "e")
  (pcase (google-colab--output-selection-at (event-start event))
    (`(,overlay . ,start)
     (let* ((display (overlay-get overlay 'after-string))
            (limit (overlay-get overlay 'google-colab-output-text-end))
            (end start)
            highlighted
            done)
       (when (< start limit)
         (unwind-protect
             (track-mouse
               (while (not done)
                 (let* ((input (read-event))
                        (release (eq (event-basic-type input) 'mouse-1)))
                   (if (or (mouse-movement-p input) release)
                       (pcase (google-colab--output-selection-at (event-end input))
                         (`(,target . ,index)
                          (when (and (eq target overlay) (/= end (min limit index)))
                            (setq end (min limit index)
                                  highlighted (copy-sequence display))
                            (add-face-text-property (min start end) (max start end) 'region nil highlighted)
                            (overlay-put overlay 'after-string highlighted))))
                     (push input unread-command-events))
                   (setq done (or release (not (mouse-movement-p input)))))))
           (when (and highlighted (eq highlighted (overlay-get overlay 'after-string)))
             (overlay-put overlay 'after-string display)))
         (when (and (overlay-buffer overlay) (/= start end))
           (overlay-put overlay 'after-string highlighted)
           (let ((selection (substring-no-properties display (min start end) (max start end)))
                 (map (make-sparse-keymap)))
             (keymap-set map "M-w" (lambda () (interactive) (kill-new selection) (message "Copied Colab output")))
             (set-transient-map map nil
                                (lambda ()
                                  (when (eq highlighted (overlay-get overlay 'after-string))
                                    (overlay-put overlay 'after-string display)))))))))))

(defun google-colab--plot-at-p (position)
  "Return non-nil if mouse POSITION is over an inline plot or its hint."
  (when-let ((hit (posn-string position)))
    (get-text-property (cdr hit) 'google-colab-plot-image (car hit))))

(defun google-colab--plot-scrolls-p (overlay axis)
  "Return non-nil if the plot on OVERLAY can scroll along AXIS."
  (let ((size (overlay-get overlay 'google-colab-output-plot-size))
        (view (overlay-get overlay 'google-colab-output-plot-view)))
    (when (and (overlay-get overlay 'google-colab-output-plot) size view)
      (if (eq axis 'vertical) (> (cdr size) (cdr view)) (> (car size) (car view))))))

(defun google-colab--set-plot-offset (overlay x y)
  "Set the plot offset on OVERLAY to X and Y, within its image bounds."
  (let* ((size (overlay-get overlay 'google-colab-output-plot-size))
         (view (overlay-get overlay 'google-colab-output-plot-view))
         (offset (cons (max 0 (min x (- (car size) (car view))))
                       (max 0 (min y (- (cdr size) (cdr view)))))))
    (unless (equal offset (overlay-get overlay 'google-colab-output-plot-offset))
      (overlay-put overlay 'google-colab-output-plot-offset offset)
      t)))

(defun google-colab--scroll-plot (overlay dx dy)
  "Pan the plot on OVERLAY by DX and DY pixels."
  (let ((offset (overlay-get overlay 'google-colab-output-plot-offset)))
    (when (google-colab--set-plot-offset overlay (+ (car offset) dx) (+ (cdr offset) dy))
      (google-colab--show-output-lines overlay (overlay-get overlay 'google-colab-output-first)))))

(defun google-colab--plot-line-view (line overlay)
  "Show the visible slice of a plot LINE on OVERLAY."
  (let* ((image (get-text-property 0 'google-colab-plot-image line))
         (view (overlay-get overlay 'google-colab-output-plot-view))
         (offset (overlay-get overlay 'google-colab-output-plot-offset))
         (display (if (and view (not (equal view (overlay-get overlay 'google-colab-output-plot-size))))
                      `((slice ,(car offset) ,(cdr offset) ,(car view) ,(cdr view)) ,image)
                    image))
         (text (copy-sequence line)))
    (put-text-property 0 (length text) 'display display text)
    text))

(defun google-colab--refresh-output-visibility (overlay)
  "Show OVERLAY's output only when its cell is visible."
  (when-let* ((position (overlay-start overlay))
              (display (or (overlay-get overlay 'google-colab-output-display)
                           (overlay-get overlay 'after-string))))
    (overlay-put overlay 'google-colab-output-display display)
    (overlay-put overlay 'after-string
                 (unless (seq-some (lambda (fold)
                                     (and (memq (overlay-get fold 'invisible) '(google-colab-section google-colab-code-cell))
                                          (<= position (overlay-end fold))))
                                   (overlays-at (max (point-min) (1- position))))
                   display))))

(defun google-colab--refresh-output-range (start end)
  "Update visibility of inline outputs from START through END."
  (save-restriction
    (widen)
    (dolist (overlay (overlays-in start (min (point-max) (1+ end))))
      (when (overlay-get overlay 'google-colab-output)
        (google-colab--refresh-output-visibility overlay)))))

(defun google-colab--set-output-display (overlay text &optional footer)
  "Display TEXT and optional FOOTER with margins on the inline output OVERLAY."
  (let* ((prefix (concat (propertize " " 'cursor t) "\n\n"))
         (limit (+ (length prefix) (length text)))
         (long (or (> (length (overlay-get overlay 'google-colab-output-lines)) google-colab--output-visible-lines)
                   (google-colab--plot-scrolls-p overlay 'vertical)))
         (display (concat prefix text footer (when (overlay-get overlay 'google-colab-output-at-end) "\n"))))
    (add-text-properties (length prefix) (+ limit (length footer))
                         (list 'keymap (if long google-colab--long-output-map google-colab--output-map)
                               'google-colab-output-overlay overlay
                               'help-echo "Drag to select, then M-w to copy.")
                         display)
    (overlay-put overlay 'google-colab-output-text-end limit)
    (overlay-put overlay 'google-colab-output-display display)
    (google-colab--refresh-output-visibility overlay)))

(defun google-colab--scroll-output (event lines)
  "Scroll the inline result at mouse EVENT by LINES."
  (let* ((position (event-start event))
         (overlay (car (google-colab--output-at position)))
         (output (and overlay (overlay-get overlay 'google-colab-output-lines))))
    (when output
      (if (and (google-colab--plot-at-p position) (google-colab--plot-scrolls-p overlay 'vertical))
          (google-colab--scroll-plot overlay 0 (* lines (frame-char-height (window-frame (posn-window position)))))
        (let* ((first (overlay-get overlay 'google-colab-output-first))
               (next (max 0 (min (+ first lines) (- (length output) google-colab--output-visible-lines)))))
          (unless (= first next)
            (google-colab--show-output-lines overlay next)))))))

(defun google-colab--scroll-table (event columns)
  "Scroll the inline table or plot at mouse EVENT horizontally by COLUMNS."
  (let* ((position (event-start event))
         (overlay (car (google-colab--output-at position)))
         (total (and overlay (overlay-get overlay 'google-colab-output-table-total))))
    (cond
     ((and overlay (google-colab--plot-at-p position) (google-colab--plot-scrolls-p overlay 'horizontal))
      (google-colab--scroll-plot overlay (* columns (frame-char-width (window-frame (posn-window position)))) 0))
     (total
      (let* ((width (overlay-get overlay 'google-colab-output-table-width))
             (left (overlay-get overlay 'google-colab-output-left))
             (next (max 0 (min (+ left columns) (- total width)))))
        (unless (= left next)
          (overlay-put overlay 'google-colab-output-left next)
          (google-colab--show-output-lines overlay (overlay-get overlay 'google-colab-output-first)))))
     (t (mwheel-scroll event)))))

(defvar-keymap google-colab--output-map
  "<down-mouse-1>" #'google-colab--select-output
  "<wheel-left>" (lambda (event) (interactive "e") (google-colab--scroll-table event -12))
  "<wheel-right>" (lambda (event) (interactive "e") (google-colab--scroll-table event 12))
  "<mouse-6>" (lambda (event) (interactive "e") (google-colab--scroll-table event -12))
  "<mouse-7>" (lambda (event) (interactive "e") (google-colab--scroll-table event 12)))

(defvar-keymap google-colab--long-output-map
  :parent google-colab--output-map
  "S-<wheel-up>" (lambda (event) (interactive "e") (google-colab--scroll-output event -3))
  "S-<wheel-down>" (lambda (event) (interactive "e") (google-colab--scroll-output event 3))
  "S-<mouse-4>" (lambda (event) (interactive "e") (google-colab--scroll-output event -3))
  "S-<mouse-5>" (lambda (event) (interactive "e") (google-colab--scroll-output event 3)))

(defun google-colab--show-output-lines (overlay first)
  "Display a page of output on OVERLAY starting at line index FIRST."
  (let* ((lines (overlay-get overlay 'google-colab-output-lines))
         (end (min (length lines) (+ first google-colab--output-visible-lines)))
         (width (overlay-get overlay 'google-colab-output-table-width))
         (total (overlay-get overlay 'google-colab-output-table-total))
         (left (overlay-get overlay 'google-colab-output-left))
         (pixels (overlay-get overlay 'google-colab-output-table-pixels))
         (page (seq-subseq lines first end))
         (plot (seq-some (lambda (line) (get-text-property 0 'google-colab-plot-image line)) page))
         (text (mapconcat (lambda (line)
                            (cond ((get-text-property 0 'google-colab-plot-image line)
                                   (google-colab--plot-line-view line overlay))
                                  ((get-text-property 0 'google-colab-table line)
                                   (google-colab--table-line-view line left width pixels))
                                  (t line)))
                          page "\n"))
         (plot-hint (when plot
                      (let ((controls (delq nil (list (when (google-colab--plot-scrolls-p overlay 'vertical) "Shift+wheel")
                                                     (when (google-colab--plot-scrolls-p overlay 'horizontal) "Scroll sideways")))))
                        (when controls
                          (propertize (concat "Plot · " (string-join controls " · ")) 'google-colab-plot-image plot)))))
         (labels (delq nil (list (when (> (length lines) google-colab--output-visible-lines)
                                  (format "Lines %d–%d of %d · Shift+wheel" (1+ first) end (length lines)))
                                (when (and total (> total width))
                                  (format "Columns %d–%d of %d · Scroll sideways" (1+ left) (+ left width) total))
                                plot-hint))))
    (overlay-put overlay 'google-colab-output-first first)
    (if labels
        (google-colab--set-output-display
         overlay text (propertize (concat "\n" (string-join labels " · ") "\n") 'face '(shadow google-colab-output-face)))
      (google-colab--set-output-display overlay (concat text "\n")))))

(defun google-colab--table-window-width (window)
  "Return the number of table columns that fit in WINDOW."
  (with-selected-window window
    (let* ((body (window-body-width window t))
           (gutter (if display-line-numbers (line-number-display-width 'pixels) 0))
           (column (window-font-width window 'fixed-pitch)))
      (max 1 (min (window-max-chars-per-line window 'fixed-pitch) (/ (1- (- body gutter)) column))))))

(defun google-colab--table-window (buffer)
  "Return the narrowest window showing BUFFER, or nil."
  (car (seq-sort-by #'google-colab--table-window-width #'< (get-buffer-window-list buffer nil t))))

(defun google-colab--set-table-window (overlay window)
  "Update the table viewport for OVERLAY to fit WINDOW.
Return non-nil when the display dimensions change."
  (let* ((font-window (or window (selected-window)))
         (width (if window (google-colab--table-window-width window) 80))
         (pixels (when (display-graphic-p (window-frame font-window))
                   (window-font-width font-window 'fixed-pitch))))
    (unless (and (equal width (overlay-get overlay 'google-colab-output-table-width))
                 (equal pixels (overlay-get overlay 'google-colab-output-table-pixels)))
      (overlay-put overlay 'google-colab-output-table-width width)
      (overlay-put overlay 'google-colab-output-table-pixels pixels)
      (overlay-put overlay 'google-colab-output-left
                   (min (or (overlay-get overlay 'google-colab-output-left) 0)
                        (max 0 (- (overlay-get overlay 'google-colab-output-table-total) width))))
      t)))

(defun google-colab--plot-window-width (window)
  "Return the horizontal space for a plot in WINDOW, in pixels."
  (with-selected-window window
    (- (window-body-width window t) (if display-line-numbers (line-number-display-width 'pixels) 0) 1)))

(defun google-colab--plot-window-height (window)
  "Return the vertical space for a plot in WINDOW, in pixels."
  (- (window-body-height window t) (* 4 (frame-char-height (window-frame window)))))

(defun google-colab--set-plot-window (overlay windows)
  "Fit the plot on OVERLAY to the available space in WINDOWS.
Return non-nil when the crop changes."
  (let* ((image (overlay-get overlay 'google-colab-output-plot))
         (windows (seq-filter (lambda (window) (display-images-p (window-frame window)))
                              (or windows (list (selected-window)))))
         (size (and image windows (image-size image t (window-frame (car windows)))))
         (view (when size
                 (cons (max 1 (min (car size) (apply #'min (mapcar #'google-colab--plot-window-width windows))))
                       (max 1 (min (cdr size) (apply #'min (mapcar #'google-colab--plot-window-height windows))))))))
    (unless (and (equal size (overlay-get overlay 'google-colab-output-plot-size))
                 (equal view (overlay-get overlay 'google-colab-output-plot-view)))
      (overlay-put overlay 'google-colab-output-plot-size size)
      (overlay-put overlay 'google-colab-output-plot-view view)
      (when view
        (let ((offset (overlay-get overlay 'google-colab-output-plot-offset)))
          (google-colab--set-plot-offset overlay (car offset) (cdr offset))))
      t)))

(defun google-colab--resize-output (window)
  "Fit inline tables and plots to the windows showing the buffer of WINDOW."
  (with-current-buffer (window-buffer window)
    (save-restriction
      (widen)
      (let ((narrowest (google-colab--table-window (current-buffer)))
            (windows (get-buffer-window-list (current-buffer) nil t)))
        (dolist (overlay (overlays-in (point-min) (point-max)))
          (let ((table-changed (and (overlay-get overlay 'google-colab-output-table-total)
                                    (google-colab--set-table-window overlay narrowest)))
                (plot-changed (and (overlay-get overlay 'google-colab-output-plot)
                                   (google-colab--set-plot-window overlay windows))))
            (when (or table-changed plot-changed)
              (google-colab--show-output-lines overlay (overlay-get overlay 'google-colab-output-first)))))))))

(defun google-colab--render-output (overlay text)
  "Render TEXT on OVERLAY, with scrolling for long results, tables and plots."
  (let* ((lines (split-string (string-remove-suffix "\n" text) "\n"))
         (table-lines (seq-filter (lambda (line) (get-text-property 0 'google-colab-table line)) lines))
         (plot (seq-some (lambda (line) (get-text-property 0 'google-colab-plot-image line)) lines)))
    (overlay-put overlay 'google-colab-output-table-total nil)
    (overlay-put overlay 'google-colab-output-plot plot)
    (when (or table-lines plot)
      (with-current-buffer (overlay-buffer overlay)
        (when table-lines
          (overlay-put overlay 'google-colab-output-table-total (apply #'max (mapcar #'string-width table-lines)))
          (overlay-put overlay 'google-colab-output-left 0)
          (google-colab--set-table-window overlay (google-colab--table-window (current-buffer))))
        (when plot
          (overlay-put overlay 'google-colab-output-plot-offset '(0 . 0))
          (google-colab--set-plot-window overlay (get-buffer-window-list (current-buffer) nil t)))
        (add-hook 'window-size-change-functions #'google-colab--resize-output nil t)))
    (if (or table-lines plot (> (length lines) google-colab--output-visible-lines))
        (progn
          (overlay-put overlay 'google-colab-output-lines (vconcat lines))
          (google-colab--show-output-lines overlay 0))
      (overlay-put overlay 'google-colab-output-lines nil)
      (google-colab--set-output-display overlay text))))

(defun google-colab--show-output (output plot location)
  "Display OUTPUT and the image from PLOT at LOCATION."
  (when-let ((source (marker-buffer location)))
    (let* ((output (google-colab--format-tables (string-trim output "\n+" "\n+")))
           (image (when (> (file-attribute-size (file-attributes plot)) 0)
                    (with-temp-buffer
                      (set-buffer-multibyte nil)
                      (insert-file-contents-literally plot)
                      (create-image (buffer-string) nil t))))
           (text (concat (unless (string-blank-p output) (concat output "\n"))
                         (when image (concat (propertize "[Colab plot]" 'google-colab-plot-image image) "\n")))))
      (with-current-buffer source
        (save-restriction
          (widen)
          (save-excursion
            (goto-char (google-colab--clear-result-at location))
            (unless (string-empty-p text)
              (add-face-text-property 0 (length text) 'google-colab-output-face t text)
              (let ((overlay (make-overlay (point) (point) nil t t)))
                (overlay-put overlay 'google-colab-output t)
                (overlay-put overlay 'google-colab-output-at-end (eobp))
                (google-colab--render-output overlay text)))))))))

(defun google-colab--filter (process chunk)
  "Collect output CHUNK from PROCESS."
  (process-put process 'google-colab-output (cons chunk (process-get process 'google-colab-output))))

(defun google-colab--output (process)
  "Return PROCESS output with terminal codes and CLI update notices removed."
  (let* ((ansi-color-context nil)
         (output (ansi-color-filter-apply (apply #'concat (reverse (process-get process 'google-colab-output)))))
         (notices (concat "^\\[colab\\] \\(?:A new version of Colab CLI is available:"
                          "\\|You can run 'colab update\\|Run 'colab update\\|To silence this check,\\).*"
                          "\\(?:\n\\|\\'\\)")))
    (replace-regexp-in-string notices "" output)))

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
                                   (if (or online (equal running "Running")) 'success 'shadow))))
    (when can-jump
      (add-text-properties 0 (length runtime-icon)
                           (list 'local-map google-colab--runtime-icon-map 'mouse-face 'mode-line-highlight)
                           runtime-icon))
    (propertize
     (replace-regexp-in-string
      "%" "%%"
      (format " %s:%s/%s/CU%s%s "
              (if online (propertize "Colab" 'face 'success) "Colab") runtime-icon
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
         ;; Keep the CLI from wrapping table rows before Emacs can align them.
         (process-environment (if (equal command "exec")
                                  (cons "COLUMNS=1024" process-environment)
                                process-environment)))
    (when (equal command "stop")
      (let ((execution (get-process name)))
        (when (and execution (equal (process-get execution 'google-colab-command) "exec"))
          (process-put execution 'google-colab-cancelled 'shutdown)
          (google-colab--discard-queue session)
          (delete-process execution))))
    (google-colab--ensure-idle session command)
    (let ((process (make-process :name name :connection-type 'pipe :noquery t
                                 :command (append (list "colab" command "-s" session) arguments)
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
  "Return code between BOUNDS, including heading comments if INCLUDE-HEADING."
  (if (and (not include-heading) (google-colab--section-heading bounds))
      ""
    (save-excursion
      (goto-char (car bounds))
      (when (looking-at google-colab--cell-marker)
        (forward-line 1))
      (google-colab--python-code (point) (cdr bounds)))))

(defun google-colab--execution-error-p (output)
  "Return non-nil if OUTPUT contain an IPython error traceback.
Older Colab CLI versions can print these tracebacks and exit successfully."
  (let ((case-fold-search nil))
    (or (string-match-p "^-+[ \t]*[[:word:]_.]+[ \t]+Traceback (most recent call last)" output)
        (string-match-p
         (concat "^  File \"[^\"\n]+\", line [0-9]+\n"
                 "\\(?: +[^\n]*\n\\)*\\(?:SyntaxError\\|IndentationError\\|TabError\\):")
         output))))

(defun google-colab--send-code (code start end &optional cell section-run)
  "Run CODE from START and show its result at END, then advance the queue.
When CELL is non-nil, clear previous output and show a cell status icon.
SECTION-RUN pairs the heading's status overlay with the last-cell flag."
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
                         (let ((image-notice (regexp-quote (format "[Image saved to: %s]" plot))))
                           (google-colab--show-output
                            (replace-regexp-in-string (concat "^" image-notice "\\(?:\n\\|\\'\\)") "" output)
                            plot location))
                         (setq completed t))
                     (set-marker location nil)
                     (when (and section-run (or (cdr section-run) failed cancelled (not completed)))
                       (google-colab--set-section-running (car section-run) nil))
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
    (if cell
        (progn
          (google-colab--clear-cell-output start end)
          (setq indicator (google-colab--cell-status-overlay start session))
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
  (list code (copy-marker start t) (copy-marker end) cell nil nil nil))

(defun google-colab--reset-batch-status (pending)
  "Reset the cell statuses of the batch starting at PENDING."
  (when-let ((count (nth 6 (car pending))))
    (setf (nth 6 (car pending)) nil)
    (dotimes (_ count)
      (when-let* ((badge (nth 4 (pop pending)))
                  ((overlay-get badge 'google-colab-cell-state)))
        (google-colab--set-cell-status badge nil)))))

(defun google-colab--discard-queue (session &optional running)
  "Discard waiting runs for SESSION and update their indicators.
When RUNNING is non-nil, keep the active run registered until it finishes."
  (dolist (entry (gethash session google-colab--queues))
    (google-colab--change-cell-queued (nth 4 entry) -1)
    (google-colab--set-section-running (car (nth 5 entry)) nil))
  (if running
      (puthash session nil google-colab--queues)
    (remhash session google-colab--queues)))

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

(defun google-colab--prepare-local-packages (session root packages)
  "Send PACKAGES from ROOT to SESSION if needed and return the setup process."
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
                               (message "Colab local package setup failed: %s" (string-trim output))))
                           (delete-file script)))))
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
          (pcase-let ((`(,code ,start ,end ,cell ,indicator . ,extras) (car pending)))
            (unless (marker-buffer start)
              (user-error "The queued Colab source buffer was closed"))
            (with-current-buffer (marker-buffer start)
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
                                              (copy-sequence google-colab-local-packages))))
                           (section-run (car extras)))
                      (google-colab--reset-batch-status pending)
                      (google-colab--set-section-running (car section-run) t)
                      (when (or (equal packages-ready (cons root packages))
                                (not (google-colab--prepare-local-packages session root packages)))
                        (puthash session (cdr pending) google-colab--queues)
                        (google-colab--change-cell-queued indicator -1)
                        (google-colab--send-code code start stop cell section-run))))))))
        ((error quit)
         (google-colab--discard-queue session)
         (google-colab--set-section-running (car (nth 5 (car pending))) nil)
         (signal (car err) (cdr err)))))))

(defun google-colab--enqueue (entries)
  "Append ENTRIES to the current session's execution queue."
  (let* ((session (google-colab--session-name))
         (pending (gethash session google-colab--queues 'idle))
         (idle (eq pending 'idle))
         (process (google-colab--execution)))
    (if idle
        (google-colab--ensure-idle session)
      (when (or (gethash session google-colab--pending-interrupts)
                (and process (process-get process 'google-colab-cancelled)))
        (user-error "A Colab interrupt is already pending")))
    (dolist (entry entries)
      (when (nth 3 entry)
        (let ((overlay (google-colab--cell-status-overlay (nth 1 entry) session)))
          (setf (nth 4 entry) overlay)
          (google-colab--change-cell-queued overlay 1))))
    (let ((queue (if idle entries (nconc pending entries))))
      (puthash session queue google-colab--queues)
      (if idle
          (google-colab--run-next session)
        (force-mode-line-update t)
        (message "Colab queued runs: %d (%s)" (length queue) session)))))

(defun google-colab--run-focused-cell (bounds folded-end)
  "Run the cell at BOUNDS, or its folded section through FOLDED-END."
  (unless (and folded-end (google-colab--run-cells (cdr bounds) folded-end (car bounds)))
    (let ((cell (if (google-colab--section-heading bounds) 'text t)))
      (google-colab--enqueue
       (list (google-colab--queue-entry (google-colab--cell-code bounds t) (car bounds) (cdr bounds) cell))))))

(defun google-colab-run-cell ()
  "Run the focused # %% cell or queue all code cells in its folded section."
  (interactive)
  (let ((bounds (google-colab--cell-bounds)))
    (google-colab--run-focused-cell bounds (google-colab--folded-section-end (google-colab--section-heading bounds)))))

(defun google-colab-run-selection ()
  "Run or queue the active selection on Colab."
  (interactive)
  (unless (use-region-p) (user-error "Select Python code to run"))
  (let ((start (region-beginning)) (end (region-end)))
    (google-colab--enqueue (list (google-colab--queue-entry (google-colab--python-code start end) start end)))))

(defun google-colab-send-cell ()
  "Run the active region or current # %% cell on Colab."
  (interactive)
  (if (use-region-p) (google-colab-run-selection) (google-colab-run-cell)))

(defun google-colab-run-cell-and-next ()
  "Run the current cell or folded section and move past it, if possible."
  (interactive)
  (let* ((bounds (google-colab--cell-bounds))
         (folded-end (google-colab--folded-section-end (google-colab--section-heading bounds)))
         (next (or folded-end (cdr bounds))))
    (google-colab--run-focused-cell bounds folded-end)
    (when (< next (point-max))
      (deactivate-mark)
      (goto-char next))))

(defun google-colab-run-cell-and-insert ()
  "Run the focused cell or folded section and insert a new cell below it."
  (interactive)
  (barf-if-buffer-read-only)
  (let* ((bounds (google-colab--cell-bounds))
         (folded-end (google-colab--folded-section-end (google-colab--section-heading bounds))))
    (google-colab--run-focused-cell bounds folded-end)
    (google-colab--insert-cell-at (or folded-end (cdr bounds)) "")))

(defun google-colab--enclosing-fold (position)
  "Return the outermost section fold covering POSITION."
  (let (outer)
    (dolist (overlay (overlays-at position) outer)
      (when (and (eq (overlay-get overlay 'invisible) 'google-colab-section)
                 (or (not outer) (< (overlay-start overlay) (overlay-start outer))))
        (setq outer overlay)))))

(defun google-colab--attach-section-runs (entries section-start)
  "Group ordered ENTRIES by their outermost fold or explicit SECTION-START."
  (save-restriction
    (widen)
    (save-excursion
      (let ((session (google-colab--session-name)) previous heading tail)
        (dolist (entry entries)
          (let ((group (or section-start (google-colab--enclosing-fold (nth 1 entry)))))
            (unless (eq group previous)
              (when tail (setcdr tail t))
              (setq previous group
                    tail nil
                    heading (when group
                              (google-colab--cell-status-overlay
                               (or section-start
                                   (progn (goto-char (overlay-start group)) (google-colab--cell-start)))
                               session))))
            (when heading
              (setq tail (cons heading nil))
              (setf (nth 5 entry) tail))))
        (when tail (setcdr tail t))))))

(defun google-colab--run-cells (start end &optional section-start)
  "Run code cells and text-only sections between START and END in order.
Return non-nil when cells were queued.  When SECTION-START is given, show
progress on that heading's separator and queue its descendant code only."
  (let (cells pending-headings)
    (save-excursion
      (goto-char start)
      ;; A heading in the range can have descendant code beyond END.
      (while (and (< (point) (point-max)) (or (< (point) end) pending-headings))
        (let* ((bounds (google-colab--cell-bounds))
               (in-range (< (car bounds) end))
               (level (car (google-colab--section-heading bounds))))
          (cond
           (level
            (while (and pending-headings (>= (caar pending-headings) level))
              (pop pending-headings))
            (when (and in-range (not section-start))
              (let ((entry (google-colab--queue-entry (google-colab--cell-code bounds t)
                                                     (car bounds) (cdr bounds) 'text)))
                (push entry cells)
                (push (cons level entry) pending-headings))))
           ((google-colab--cell-has-body-p bounds)
            ;; An executable cell makes each open heading a section summary.
            (dolist (heading pending-headings)
              (setf (nth 3 (cdr heading)) nil))
            (setq pending-headings nil)
            (when in-range
              (let ((code (google-colab--cell-code bounds t)))
                (push (google-colab--queue-entry code (car bounds) (cdr bounds) t) cells)))))
          (goto-char (cdr bounds)))))
    (unless section-start
      (setq cells (seq-filter (lambda (entry) (nth 3 entry)) cells)))
    (cond
     (cells
      (setq cells (nreverse cells))
      (google-colab--attach-section-runs cells section-start)
      (setf (nth 6 (car cells)) (length cells))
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
        (google-colab--discard-queue session t)
        (process-put execution 'google-colab-cancelled 'interrupt)
        (force-mode-line-update t)
        (message "Interrupting Colab cell…")
        (google-colab--request-interrupt
         endpoint token
         (lambda (status)
           (remhash session google-colab--pending-interrupts)
           (if (and (integerp status) (<= 200 status 299))
               (when (process-live-p execution)
                 (message "Colab acknowledged the interrupt. Waiting for the CLI to exit…")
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
       ((or (= (line-beginning-position) (car bounds))
            (google-colab--section-fold-at (point))
            (= (line-beginning-position)
               (save-excursion
                 (goto-char (car bounds))
                 (forward-line 1)
                 (skip-chars-forward " \t\n\r" (cdr bounds))
                 (line-beginning-position))))
        command)))))

(defun google-colab-speed-toggle-section ()
  "Cycle the Colab section or toggle a code cell fold, keeping point in place."
  (interactive)
  (save-excursion
    (if-let ((bounds (google-colab--text-cell-bounds)))
        (google-colab--cycle-section bounds)
      (let* ((bounds (google-colab--cell-bounds))
             (start (progn (goto-char (car bounds)) (line-end-position)))
             (fold (seq-find (lambda (overlay)
                               (eq (overlay-get overlay 'invisible) 'google-colab-code-cell))
                             (overlays-at start))))
        (if fold
            (google-colab--unfold-section fold)
          (google-colab--fold-cell-body bounds))))))

(defun google-colab--speed-delete-cell ()
  "Delete the Colab cell, including its folded section if present."
  (interactive)
  (google-colab-delete-cell t))

(defun google-colab--speed-move-cell-next ()
  "Move the current Colab cell or folded section down."
  (interactive)
  (google-colab-move-cell-next t))

(defun google-colab--speed-move-cell-previous ()
  "Move the current Colab cell or folded section up."
  (interactive)
  (google-colab-move-cell-previous t))

(defvar google-colab-speed-key-map
  (let ((map (make-sparse-keymap)))
    (dolist (binding '(("n" . google-colab-next-cell)
                       ("p" . google-colab-previous-cell)
                       ("f" . google-colab-next-sibling-section)
                       ("b" . google-colab-previous-sibling-section)
                       ("u" . google-colab-up-section)
                       ("r" . google-colab-run-cell-and-next)
                       ("i" . google-colab-interrupt)
                       ("q" . google-colab-clear-cell-output)
                       ("N" . google-colab--speed-move-cell-next)
                       ("P" . google-colab--speed-move-cell-previous)
                       ("d" . google-colab--speed-delete-cell)))
      (keymap-set map (car binding)
                  (list 'menu-item "" (cdr binding) :filter #'google-colab--speed-cell-key)))
    (dolist (key '("TAB" "<tab>"))
      (keymap-set map key
                  '(menu-item "" google-colab-speed-toggle-section :filter google-colab-speed-folding-key)))
    (dolist (key '("<backtab>" "S-<tab>"))
      (keymap-set map key
                  '(menu-item "" google-colab-toggle-all-sections :filter google-colab-speed-folding-key)))
    map)
  "Optional speed keys for `google-colab-mode'.")

;;;###autoload
(define-minor-mode google-colab-mode
  "Enable Colab shortcuts, cell highlighting, and mode-line status."
  :keymap google-colab-mode-map
  (font-lock-remove-keywords nil google-colab--cell-keywords)
  (if google-colab-mode
      (progn
        (font-lock-add-keywords nil google-colab--cell-keywords 'append)
        (add-hook 'before-change-functions #'google-colab--remember-section-levels nil t)
        (add-hook 'after-change-functions #'google-colab--refontify-text-cell t t))
    (remove-hook 'before-change-functions #'google-colab--remember-section-levels t)
    (remove-hook 'after-change-functions #'google-colab--refontify-text-cell t)
    (save-restriction
      (widen)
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
                  (make-composed-keymap (list google-colab-mode-map google-colab-speed-key-map)))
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

(defun google-colab--terminal-command (command)
  "Run interactive CLI COMMAND in a terminal for the current session."
  (let ((session (google-colab--session-name))
        (cli (or (executable-find "colab") (user-error "Colab is not available in exec-path"))))
    (google-colab--ensure-idle session)
    (require 'term)
    (let* ((buffer (make-term (google-colab--process-name session) cli nil command "-s" session))
           (process (get-buffer-process buffer)))
      (process-put process 'google-colab-command command)
      (add-function :after (process-sentinel process) (lambda (_process _event) (force-mode-line-update t)))
      (with-current-buffer buffer
        (term-char-mode))
      (pop-to-buffer buffer)
      (force-mode-line-update t))))

;;;###autoload
(defun google-colab-auth ()
  "Authenticate the current Colab session for Google Cloud services.
Sign in in the browser, then enter the code in the Emacs minibuffer."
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
             (message "%s (%s)" result session)))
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

;;;###autoload
(defun google-colab-drivemount ()
  "Mount Google Drive at /content/drive in the current Colab session.
Follow the authorization prompts in the terminal that opens."
  (interactive)
  (google-colab--terminal-command "drivemount"))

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
