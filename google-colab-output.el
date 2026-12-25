;;; google-colab-output.el --- Inline results for Google Colab -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Hitoshi Uchida <hitoshi.uchida@gmail.com>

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

;; Display cell text, tables, and plots inside the source buffer.

;;; Code:

(require 'cl-lib)
(require 'mwheel)
(require 'seq)
(require 'subr-x)
(require 'svg)

(defvar google-colab--output-map)
(defvar google-colab--long-output-map)
(defvar google-colab--output-scrollbar-map)

(defcustom google-colab-output-max-height 0.5
  "Maximum height of inline cell output, shared by text, tables and plots.
A float greater than 0 and at most 1 gives a fraction of the window body
height.  A positive integer gives a height in pixels.  A list such as
`(lines 12)' gives the height in window text lines, including margins and
hints.  Larger plots can be scrolled."
  :type '(choice (restricted-sexp :tag "Fraction of window height"
                                  :value 0.5
                                  :match-alternatives ((lambda (value) (and (floatp value) (< 0 value) (<= value 1)))))
                 (list :tag "Height in text lines"
                       (const lines)
                       (restricted-sexp :tag "Line count"
                                        :value 20
                                        :match-alternatives ((lambda (value) (and (integerp value) (> value 0))))))
                 (restricted-sexp :tag "Maximum height in pixels"
                                  :value 300
                                  :match-alternatives ((lambda (value) (and (integerp value) (> value 0))))))
  :group 'google-colab)

(defface google-colab-output-face
  '((((class color) (background dark)) :background "gray20" :foreground "gainsboro" :extend t)
    (((class color) (background light)) :background "gray90" :foreground "gray15" :extend t)
    (t :extend t))
  "Face for inline Colab cell output."
  :group 'google-colab)

(defface google-colab-output-scrollbar-track-face
  '((((background dark)) :background "gray30")
    (t :background "gray80"))
  "Face for the inline output scrollbar track."
  :group 'google-colab)

(defface google-colab-output-scrollbar-thumb-face
  '((((background dark)) :background "gray65")
    (t :background "gray45"))
  "Face for the inline output scrollbar thumb."
  :group 'google-colab)

(defconst google-colab--scrollbar-width 8)
(defconst google-colab--output-properties '(google-colab-output my-colab-output my-colab-plot))

(defun google-colab--remove-output (start end)
  "Remove inline Colab overlays between START and END."
  (dolist (property google-colab--output-properties)
    (remove-overlays start end property t)))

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

(defun google-colab--keep-output-above-inserted-lines (beg end)
  "Keep results anchored before any newline inserted between BEG and END."
  (save-excursion
    (goto-char beg)
    (when (search-forward "\n" end t)
      (let ((anchor (1- (point))))
        (dolist (overlay (overlays-in end end))
          (when (and (overlay-get overlay 'google-colab-output) (= (overlay-start overlay) end))
            (move-overlay overlay anchor anchor)))))))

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
        (pixels (when (display-graphic-p)
                  (string-pixel-width (propertize " " 'face 'fixed-pitch))))
        aligned)
    (dolist (row rows)
      (setq widths
            (seq-mapn (lambda (width cell)
                        (max width (string-width cell)
                             ;; Fallback fonts can draw Unicode glyphs wider than their column count.
                             (if (and pixels (> pixels 0) (string-match-p "[^[:ascii:]]" cell))
                                 (ceiling (string-pixel-width (propertize cell 'face 'fixed-pitch)) pixels)
                               0)))
                      widths row)))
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

(defun google-colab--numeric-table-index-p (cell)
  "Return non-nil when CELL looks like an integer row index."
  (and cell (string-match-p "\\`[+-]?[0-9]+\\'" cell)))

(defun google-colab--rich-table-row-p (line width)
  "Return non-nil if LINE is a nonempty, padded Rich table row of WIDTH columns."
  (and line (string-prefix-p " " line) (string-suffix-p " " line)
       (not (string-blank-p line)) (= (string-width line) width)))

(defun google-colab--format-pipe-table (header lines rule)
  "Format a pipe table with HEADER and LINES, returning the result and remaining lines.
RULE matches the pipe separator at the start of LINES."
  (let* ((separator (pop lines))
         (columns (length (split-string separator "|")))
         (terminal-width (string-width separator))
         (rows (list (google-colab--table-cells header)))
         (raw (list separator header))
         (padded (string-match-p "[ \t]\\{2,\\}$" separator))
         (numeric-index
          (and (member (caar rows) '("" "id" "index"))
               (google-colab--numeric-table-index-p
                (and lines (car (google-colab--table-cells (car lines))))))))
    (while (and (car lines)
                (or (not padded) (>= (string-width (car lines)) terminal-width))
                (or (not numeric-index)
                    (google-colab--numeric-table-index-p (car (google-colab--table-cells (car lines)))))
                (or (> (length (google-colab--table-cells (car lines))) 1)
                    (and (cadr lines)
                         (>= (string-width (car lines)) terminal-width)
                         (string-match-p "^[ \t]*|[ \t]" (cadr lines))))
                (not (and (cadr lines) (string-match-p rule (cadr lines)))))
      (let* ((fragment (car lines))
             (row (string-trim fragment))
             (cells (google-colab--table-cells row)))
        (push (pop lines) raw)
        ;; Rich may wrap a logical row before its final columns.
        (while (and (car lines) (not (string-blank-p (car lines)))
                    (not (and (cadr lines) (string-match-p rule (cadr lines))))
                    (or (and (< (length cells) columns)
                             (let ((next (google-colab--table-cells (car lines))))
                               (and (or (< (length next) columns)
                                        (and (= (length next) columns) (string-empty-p (car next))))
                                    (or (not numeric-index)
                                        (not (google-colab--numeric-table-index-p (car next))))
                                    (or (> (length next) 1)
                                        (and padded (>= (string-width fragment) terminal-width))))))
                        (google-colab--table-continuation-p fragment (car lines) terminal-width)))
          (setq fragment (car lines)
                row (concat row " " (string-trim fragment))
                cells (google-colab--table-cells row))
          (push (pop lines) raw))
        (push cells rows)))
    (cons (if (seq-every-p (lambda (row) (= (length row) columns)) rows)
              (google-colab--format-table (nreverse rows))
            (string-join (nreverse raw) "\n"))
          lines)))

(defun google-colab--format-tables (output)
  "Align tables serialized by the Colab CLI within OUTPUT."
  (let ((rule "^---\\(?:|---\\)+[ \t]*$")
        (rich-rule "^ ─+ $"))
    (if (not (or (string-match-p rule output) (string-match-p rich-rule output)))
        output
      (let ((lines (split-string output "\n")) formatted)
        (while lines
          (let ((line (pop lines)))
            (cond
             ((and (car lines) (string-match-p rich-rule (car lines))
                   (google-colab--rich-table-row-p line (string-width (car lines))))
              ;; Rich leaves no unambiguous column delimiters.  Keep its spacing.
              (let* ((separator (pop lines))
                     (width (string-width separator))
                     (rows (list separator line)))
                (while (google-colab--rich-table-row-p (car lines) width)
                  (push (pop lines) rows))
                (push (propertize (string-join (nreverse rows) "\n")
                                  'face 'fixed-pitch 'google-colab-table width 'google-colab-table-layout 'rich)
                      formatted)))
             ((and (car lines) (string-match-p rule (car lines)))
              (pcase-let ((`(,table . ,rest) (google-colab--format-pipe-table line lines rule)))
                (push table formatted)
                (setq lines rest)))
             (t (push line formatted)))))
        (string-join (nreverse formatted) "\n")))))

(defun google-colab--table-line-view (line left width character-pixels &optional prefix-pixels)
  "Show WIDTH columns of a table LINE, starting at LEFT display columns.
Use CHARACTER-PIXELS to align separators after any PREFIX-PIXELS of indentation."
  (let* ((table-width (get-text-property 0 'google-colab-table line))
         (total (if (integerp table-width) table-width (string-width line)))
         (start (min left (max 0 (- total width))))
         (visible (copy-sequence (truncate-string-to-width line (min total (+ start width)) start ?\s))))
    (put-text-property 0 (length visible) 'face (get-text-property 0 'face line) visible)
    (when character-pixels
      (let ((pos 0)
            (padding-pattern (if (eq (get-text-property 0 'google-colab-table-layout line) 'rich)
                                 "\\(  +\\)[^ ]" "\\( +\\)|")))
        (while (string-match padding-pattern visible pos)
          (let* ((padding (match-beginning 0))
                 (edge (match-end 1))
                 (pixels (+ (or prefix-pixels 0)
                            (* character-pixels (string-width (substring visible 0 edge))))))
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

(defun google-colab--output-selection-text (display start end)
  "Return the text between START and END in DISPLAY, omitting scrollbars."
  (let (parts)
    (while (< start end)
      (let ((next (next-single-property-change start 'google-colab-scrollbar display end)))
        (unless (get-text-property start 'google-colab-scrollbar display)
          (push (substring-no-properties display start next) parts))
        (setq start next)))
    (apply #'concat (nreverse parts))))

(defun google-colab--close-output-view ()
  "Close the temporary Colab output buffer."
  (interactive)
  (quit-window t))

(defvar-keymap google-colab-output-view-mode-map
  "<escape>" #'google-colab--close-output-view
  "q" #'google-colab--close-output-view)

(define-derived-mode google-colab-output-view-mode special-mode "Colab Output"
  "Read a full Colab cell result."
  (setq-local truncate-lines t))

(defun google-colab--insert-full-output (overlay)
  "Insert the full result from OVERLAY into the current buffer."
  (let ((snapshot (overlay-get overlay 'google-colab-output-snapshot))
        (lines (overlay-get overlay 'google-colab-output-lines)))
    (cond
     (snapshot (insert (funcall snapshot)))
     (lines
      (let ((pixels (when (display-graphic-p) (window-font-width nil 'fixed-pitch))))
        (seq-doseq (line lines)
          (let ((width (get-text-property 0 'google-colab-table line))
                (image (get-text-property 0 'google-colab-plot-image line)))
            (cond (width
                   (insert (google-colab--table-line-view
                            (propertize line 'face 'fixed-pitch) 0 width pixels)))
                  ((and image (display-images-p))
                   (insert (propertize (substring-no-properties line) 'display image)))
                  (t (insert (substring-no-properties line)))))
          (insert "\n"))))
     (t
      (let* ((display (overlay-get overlay 'google-colab-output-display))
             (start (text-property-any 0 (length display) 'google-colab-output-overlay overlay display))
             (end (overlay-get overlay 'google-colab-output-text-end)))
        (when start
          (insert (substring-no-properties display start end))))))))

(defun google-colab--open-output-view (event)
  "Open the full Colab result at mouse EVENT in a temporary buffer."
  (interactive "e")
  (let* ((position (event-start event))
         (overlay (car (google-colab--output-at position))))
    (when overlay
      (select-window (posn-window position))
      (let ((buffer (generate-new-buffer "*Colab Output*")))
        (pop-to-buffer buffer '(display-buffer-same-window))
        (google-colab-output-view-mode)
        (let ((inhibit-read-only t))
          (google-colab--insert-full-output overlay))
        (goto-char (point-min))
        (set-buffer-modified-p nil)))))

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
           (let ((selection (google-colab--output-selection-text display (min start end) (max start end)))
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

(defun google-colab--set-output-at-end (overlay at-end)
  "Adjust OVERLAY's trailing margin when it moves to or from buffer end."
  (unless (eq (overlay-get overlay 'google-colab-output-at-end) at-end)
    (overlay-put overlay 'google-colab-output-at-end at-end)
    (when-let ((display (or (overlay-get overlay 'google-colab-output-display)
                            (overlay-get overlay 'after-string))))
      (overlay-put overlay 'google-colab-output-display
                   (if at-end
                       (concat display (propertize "\n" 'face '(:inherit default :extend t)))
                     (string-remove-suffix "\n" display))))))

(defun google-colab--set-output-display (overlay text &optional footer)
  "Display TEXT and optional FOOTER with margins on the inline output OVERLAY."
  (let* ((margin-face '(:inherit default :extend t))
         (prefix (propertize " \n\n" 'face margin-face))
         (limit (+ (length prefix) (length text)))
         (long (or (> (length (overlay-get overlay 'google-colab-output-lines))
                      (or (overlay-get overlay 'google-colab-output-page-size) 0))
                   (google-colab--plot-scrolls-p overlay 'vertical)))
         (footer (concat footer
                         (unless (string-suffix-p "\n" (or footer text)) "\n")
                         (propertize "Double-click for full output\n" 'face '(shadow google-colab-output-face))))
         (display (concat prefix text footer
                          (when (overlay-get overlay 'google-colab-output-at-end)
                            (propertize "\n" 'face margin-face)))))
    (put-text-property 0 1 'cursor t display)
    (let ((start (length prefix))
          (end (+ limit (length footer))))
      (put-text-property start end 'google-colab-output-overlay overlay display)
      (while (< start end)
        (let* ((bar (get-text-property start 'google-colab-scrollbar display))
               (axis (car-safe bar))
               (next (next-single-property-change start 'google-colab-scrollbar display end)))
          (add-text-properties
           start next
           (list 'keymap (cond (axis google-colab--output-scrollbar-map)
                               (long google-colab--long-output-map)
                               (t google-colab--output-map))
                 'help-echo (pcase axis
                              ('table "Click or drag to scroll the table sideways")
                              ('plot-x "Click or drag to scroll the plot sideways")
                              ((pred identity) "Click or drag to scroll")
                              (_ "Double-click for full output. Drag to select, then M-w to copy.")))
           display)
          (setq start next))))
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
          (let* ((height (cdr (overlay-get overlay 'google-colab-output-plot-view)))
                 (pixels (* lines (frame-char-height (window-frame (posn-window position))))))
            (google-colab--scroll-plot overlay 0 (max (- height) (min pixels height))))
        (let* ((height (or (overlay-get overlay 'google-colab-output-page-size) (length output)))
               (first (overlay-get overlay 'google-colab-output-first))
               (step (max (- height) (min lines height)))
               (next (max 0 (min (+ first step) (- (length output) height)))))
          (unless (= first next)
            (google-colab--show-output-lines overlay next)))))))

(defun google-colab--set-table-left (overlay column)
  "Show the table on OVERLAY starting at COLUMN, within its scroll range."
  (let* ((total (overlay-get overlay 'google-colab-output-table-total))
         (width (overlay-get overlay 'google-colab-output-table-width))
         (left (max 0 (min column (- total width)))))
    (unless (= left (overlay-get overlay 'google-colab-output-left))
      (overlay-put overlay 'google-colab-output-left left)
      (google-colab--show-output-lines overlay (overlay-get overlay 'google-colab-output-first)))))

(defun google-colab--scroll-table (event columns)
  "Scroll the inline table or plot at mouse EVENT horizontally by COLUMNS."
  (let* ((position (event-start event))
         (overlay (car (google-colab--output-at position)))
         (total (and overlay (overlay-get overlay 'google-colab-output-table-total))))
    (cond
     ((and overlay (google-colab--plot-at-p position) (google-colab--plot-scrolls-p overlay 'horizontal))
      (google-colab--scroll-plot overlay (* columns (frame-char-width (window-frame (posn-window position)))) 0))
     (total
      (google-colab--set-table-left overlay (+ (overlay-get overlay 'google-colab-output-left) columns)))
     (t (mwheel-scroll event)))))

(defun google-colab--scroll-stalled-output (lines)
  "Advance LINES through an inline result at the top of the window."
  (when (and (integerp lines) (> lines 0) (display-graphic-p))
    (let ((start (save-excursion (goto-char (window-start)) (line-beginning-position)))
          (next (save-excursion (goto-char (window-start)) (line-beginning-position 2))))
      (when (and (< start next)
                 (seq-some (lambda (overlay)
                             (and (overlay-get overlay 'google-colab-output)
                                  (overlay-get overlay 'after-string)
                                  (< (overlay-start overlay) next)))
                           (overlays-in start next)))
        (let ((remaining (cdr (window-text-pixel-size nil start next nil nil nil t)))
              (pixels (* lines (default-line-height))))
          (if (< pixels remaining)
              (progn
                (set-window-start nil start t)
                (set-window-vscroll nil (+ (window-vscroll nil t) pixels) t))
            (set-window-start nil next t)
            (set-window-vscroll nil 0 t)))
        (when (< (point) next)
          (goto-char next))
        t))))

(defun google-colab--wheel-scroll (event &optional arg)
  "Run ordinary wheel EVENT with ARG, advancing past a stalled output."
  (interactive (list last-input-event current-prefix-arg))
  (let* ((scroll mwheel-scroll-up-function)
         (mwheel-scroll-up-function
          (lambda (&optional lines)
            (let ((start (window-start))
                  (offset (window-vscroll nil t)))
              (unless (and (or (> offset 0) (save-excursion (goto-char start) (eolp)))
                           (google-colab--scroll-stalled-output lines))
                (funcall scroll lines)
                (when (and (= start (window-start)) (= offset (window-vscroll nil t)))
                  (google-colab--scroll-stalled-output lines)))))))
    (mwheel-scroll event arg)))

(put 'google-colab--wheel-scroll 'scroll-command t)

(defun google-colab--recenter-with-output (arg)
  "Handle recenter ARG when the window must scroll through a result."
  (when (display-graphic-p)
    (let* ((window (selected-window))
           (row (window-font-height window 'default))
           (height (window-body-height window t))
           (target (cond ((or (not arg) (consp arg)) (/ height 2))
                         ((integerp arg) (if (< arg 0) (+ height (* row arg)) (* row arg))))))
      (when (and target (> target 0))
        (let* ((estimate (window-text-pixel-size window (cons (point) (- target)) (point) nil nil nil t))
               (start (save-excursion
                        (goto-char (or (nth 2 estimate) (point-min)))
                        (line-beginning-position))))
          (when (seq-some (lambda (overlay)
                            (and (overlay-get overlay 'google-colab-output)
                                 (overlay-get overlay 'after-string)))
                          (overlays-in start (line-beginning-position 2)))
            ;; Virtual output rows share a buffer position, so use a pixel offset.
            (set-window-vscroll window 0 t)
            (let* ((distance (cdr (window-text-pixel-size window start (point) nil nil nil t)))
                   (offset (max 0 (- distance target))))
              (set-window-start window start t)
              (set-window-vscroll window offset t)
              (when (> offset 0)
                (set-window-parameter window 'google-colab-recenter-view (list (current-buffer) start offset))))
            t))))))

(defun google-colab--recenter-command (original &optional arg redisplay)
  "Run ORIGINAL with ARG and REDISPLAY, accounting for inline results in Colab."
  (let ((colab-recenter (and (bound-and-true-p google-colab-mode)
                             (memq this-command '(recenter recenter-top-bottom)))))
    (when colab-recenter
      (set-window-parameter nil 'google-colab-recenter-view nil))
    (unless (and colab-recenter (google-colab--recenter-with-output arg))
      (funcall original arg redisplay))))

(advice-add 'recenter :around #'google-colab--recenter-command)

(defun google-colab--keep-recenter-offset (original &rest args)
  "Call ORIGINAL with ARGS and preserve the recentered view during line motion."
  (if (and (bound-and-true-p google-colab-mode)
           (memq this-command '(next-line previous-line)))
      (let* ((window (selected-window))
             (buffer (current-buffer))
             (start (window-start window))
             (offset (window-vscroll window t))
             (preserve (and (> offset 0)
                            (equal (window-parameter window 'google-colab-recenter-view)
                                   (list buffer start offset)))))
        (prog1 (apply original args)
          ;; Emacs clears vscroll in line-move, even when the window start stays put.
          (when (and preserve (eq window (selected-window)) (eq buffer (window-buffer window))
                     (= start (window-start window))
                     (zerop (window-vscroll window t)))
            (set-window-vscroll window offset t))))
    (apply original args)))

(advice-add 'line-move :around #'google-colab--keep-recenter-offset)

(defvar-keymap google-colab--wheel-scroll-map
  "<remap> <mwheel-scroll>" #'google-colab--wheel-scroll)

(defvar-keymap google-colab--output-map
  "<down-mouse-1>" #'google-colab--select-output
  "<double-down-mouse-1>" #'ignore
  "<double-mouse-1>" #'google-colab--open-output-view
  "S-<wheel-left>" (lambda (event) (interactive "e") (google-colab--scroll-table event -12))
  "S-<wheel-right>" (lambda (event) (interactive "e") (google-colab--scroll-table event 12))
  "S-<mouse-6>" (lambda (event) (interactive "e") (google-colab--scroll-table event -12))
  "S-<mouse-7>" (lambda (event) (interactive "e") (google-colab--scroll-table event 12)))

(defvar-keymap google-colab--long-output-map
  :parent google-colab--output-map
  "S-<wheel-up>" (lambda (event) (interactive "e") (google-colab--scroll-output event -3))
  "S-<wheel-down>" (lambda (event) (interactive "e") (google-colab--scroll-output event 3))
  "S-<mouse-4>" (lambda (event) (interactive "e") (google-colab--scroll-output event -3))
  "S-<mouse-5>" (lambda (event) (interactive "e") (google-colab--scroll-output event 3)))

(defun google-colab--scrollbar-metrics (track offset visible total minimum-thumb)
  "Return thumb position and size for TRACK, given OFFSET, VISIBLE and TOTAL.
MINIMUM-THUMB is measured in the same units as TRACK."
  (let* ((thumb (min (max 1 (1- track)) (max minimum-thumb (round (* track visible) total))))
         (start (round (* (- track thumb) offset) (- total visible))))
    (cons start thumb)))

(defun google-colab--scrollbar-svg-color (face fallback)
  "Return the background of FACE as an SVG color, or FALLBACK."
  (if-let* ((name (face-background face nil t))
            (rgb (color-values name)))
      ;; Emacs accepts X11 names such as gray30 that SVG renderers reject.
      (apply #'format "#%02x%02x%02x" (mapcar (lambda (channel) (ash channel -8)) rgb))
    fallback))

(defun google-colab--scrollbar-image (width height x y thumb-width thumb-height &optional ascent)
  "Draw a scrollbar of WIDTH by HEIGHT, with a THUMB-WIDTH by THUMB-HEIGHT thumb at X, Y.
Use ASCENT to align the image with adjacent text."
  (let ((svg (svg-create width height)))
    (svg-rectangle svg 0 0 width height
                   :fill (google-colab--scrollbar-svg-color 'google-colab-output-scrollbar-track-face "#666666"))
    (when (and (> thumb-width 0) (> thumb-height 0))
      (svg-rectangle svg x y thumb-width thumb-height
                     :fill (google-colab--scrollbar-svg-color 'google-colab-output-scrollbar-thumb-face "#cccccc")))
    (svg-image svg :scale 1 :ascent (or ascent 50))))

(defun google-colab--horizontal-scrollbar (axis width offset visible total &optional plot)
  "Draw a horizontal track for AXIS of WIDTH pixels with OFFSET, VISIBLE and TOTAL.
PLOT identifies the image when the track controls plot panning."
  (when (> width 1)
    (pcase-let ((`(,left . ,thumb) (google-colab--scrollbar-metrics width offset visible total 6))
                (height google-colab--scrollbar-width))
      (propertize " " 'display (google-colab--scrollbar-image width height left 0 thumb height)
                  'google-colab-plot-image plot
                  'google-colab-scrollbar (list axis 0 left thumb width)
                  'mouse-face 'highlight))))

(defun google-colab--scrollbar-piece (axis start height metrics &optional plot precise)
  "Draw a scrollbar segment for AXIS from START for HEIGHT pixels.
METRICS contains the thumb start and size.  PLOT identifies a plot segment.
PRECISE draws a pixel-sized thumb for a track occupying a single text row."
  (pcase-let* ((`(,thumb-start . ,thumb-height) metrics)
               (width google-colab--scrollbar-width)
               (low (max start thumb-start))
               (high (min (+ start height) (+ thumb-start thumb-height)))
               (image (or plot precise))
               (display (if image
                            (google-colab--scrollbar-image
                             width height 0 (- low start) width (max 0 (- high low)) (unless plot 'center))
                          `(space :width (,width))))
               (face (unless image
                       (let* ((midpoint (+ start (/ height 2)))
                              (thumb (<= low midpoint (1- high)))
                              (color (if thumb
                                         (or (face-background 'google-colab-output-scrollbar-thumb-face nil t) "#cccccc")
                                       (or (face-background 'google-colab-output-scrollbar-track-face nil t) "#666666"))))
                         ;; Vertical box edges fill the actual row height, including line spacing.
                         `(:box (:line-width (,(- (/ width 2)) . 0) :color ,color))))))
    (concat (propertize " " 'display `(space :align-to (- right (,(+ width 2))))
                        'google-colab-scrollbar t)
            (propertize " " 'display display 'face face 'google-colab-plot-image plot
                        'google-colab-scrollbar (list axis start thumb-start thumb-height)
                        'mouse-face 'highlight))))

(defun google-colab--scrollbar-seek (overlay axis position track thumb)
  "Move OVERLAY's scrollbar on AXIS to POSITION within TRACK for a THUMB of its size."
  (let* ((range (pcase axis
                  ('plot (- (cdr (overlay-get overlay 'google-colab-output-plot-size))
                            (cdr (overlay-get overlay 'google-colab-output-plot-view))))
                  ('plot-x (- (car (overlay-get overlay 'google-colab-output-plot-size))
                              (car (overlay-get overlay 'google-colab-output-plot-view))))
                  ('table (- (overlay-get overlay 'google-colab-output-table-total)
                             (overlay-get overlay 'google-colab-output-table-width)))
                  ('text (- (length (overlay-get overlay 'google-colab-output-lines))
                            (overlay-get overlay 'google-colab-output-page-size)))))
         (travel (max 1 (- track thumb)))
         (offset (round (* range (max 0 (min position travel))) travel)))
    (pcase axis
      ('plot (google-colab--scroll-plot overlay 0 (- offset (cdr (overlay-get overlay 'google-colab-output-plot-offset)))))
      ('plot-x (google-colab--scroll-plot overlay (- offset (car (overlay-get overlay 'google-colab-output-plot-offset))) 0))
      ('table (google-colab--set-table-left overlay offset))
      ('text (unless (= offset (overlay-get overlay 'google-colab-output-first))
               (google-colab--show-output-lines overlay offset))))))

(defun google-colab--drag-output-scrollbar (event)
  "Scroll inline output by clicking or dragging its scrollbar with EVENT."
  (interactive "e")
  (let* ((position (event-start event))
         (hit (posn-string position))
         (overlay (car (google-colab--output-at position)))
         (bar (and hit (get-text-property (cdr hit) 'google-colab-scrollbar (car hit)))))
    (when (and overlay (consp bar))
      (pcase-let* ((`(,axis ,start ,thumb-start ,thumb-size . ,extent) bar)
                   (coordinate (if (memq axis '(table plot-x)) #'car #'cdr))
                   (local (funcall coordinate (posn-object-x-y position)))
                   (track (or (car extent)
                              (overlay-get overlay (if (eq axis 'plot) 'google-colab-output-plot-track
                                                     'google-colab-output-text-track)))))
        (when (and (numberp local) track)
          (let* ((clicked (+ start local))
                 (grab (if (<= thumb-start clicked (1- (+ thumb-start thumb-size)))
                             (- clicked thumb-start)
                           (/ thumb-size 2)))
                 (origin (- (funcall coordinate (posn-x-y position)) clicked))
                 (window (posn-window position))
                 done)
            (google-colab--scrollbar-seek overlay axis (- clicked grab) track thumb-size)
            (track-mouse
              (while (and (not done) (overlay-buffer overlay))
                (let ((input (read-event)))
                  (if (mouse-movement-p input)
                      (let ((target (event-end input)))
                        (when (eq (posn-window target) window)
                          (google-colab--scrollbar-seek
                           overlay axis (- (funcall coordinate (posn-x-y target)) origin grab) track thumb-size)))
                    (unless (memq (event-basic-type input) '(mouse-1 down-mouse-1))
                      (push input unread-command-events))
                    (setq done t)))))))))))

(defvar-keymap google-colab--output-scrollbar-map
  :parent google-colab--long-output-map
  "<down-mouse-1>" #'google-colab--drag-output-scrollbar
  "<double-mouse-1>" #'ignore)

(defun google-colab--show-output-lines (overlay first)
  "Display a page of output on OVERLAY starting at line index FIRST."
  (let* ((lines (overlay-get overlay 'google-colab-output-lines))
         (count (or (overlay-get overlay 'google-colab-output-page-size) (length lines)))
         (first (min first (max 0 (- (length lines) count))))
         (end (min (length lines) (+ first count)))
         (width (overlay-get overlay 'google-colab-output-table-width))
         (text-width (overlay-get overlay 'google-colab-output-text-width))
         (total (overlay-get overlay 'google-colab-output-table-total))
         (left (overlay-get overlay 'google-colab-output-left))
         (pixels (overlay-get overlay 'google-colab-output-table-pixels))
         (table-prefix (overlay-get overlay 'google-colab-output-table-prefix))
         (page (seq-subseq lines first end))
         (plot (seq-some (lambda (line) (get-text-property 0 'google-colab-plot-image line)) page))
         (row (overlay-get overlay 'google-colab-output-scrollbar-row))
         (text-rows (- (length page) (if plot 1 0)))
         (text-track (when (and row (> (length lines) count))
                       (* row (max 1 text-rows))))
         (text-thumb (when text-track
                       (google-colab--scrollbar-metrics
                        text-track first count (length lines) (if (> text-rows 1) row 6))))
         (plot-track (when (and row plot (google-colab--plot-scrolls-p overlay 'vertical))
                       (cdr (overlay-get overlay 'google-colab-output-plot-view))))
         (plot-thumb (when plot-track
                       (google-colab--scrollbar-metrics
                        plot-track (cdr (overlay-get overlay 'google-colab-output-plot-offset)) plot-track
                        (cdr (overlay-get overlay 'google-colab-output-plot-size)) 6)))
         (table-bar (when (and row pixels total (> total width)
                               (seq-some (lambda (line) (get-text-property 0 'google-colab-table line)) page))
                      (google-colab--horizontal-scrollbar 'table (* width pixels) left width total)))
         (plot-bar (when (and row plot (google-colab--plot-scrolls-p overlay 'horizontal))
                     (let ((visible (car (overlay-get overlay 'google-colab-output-plot-view))))
                       (google-colab--horizontal-scrollbar
                        'plot-x visible (car (overlay-get overlay 'google-colab-output-plot-offset)) visible
                        (car (overlay-get overlay 'google-colab-output-plot-size)) plot))))
         (text-top 0)
         (text (mapconcat (lambda (line)
                            (if (get-text-property 0 'google-colab-plot-image line)
                                (concat (google-colab--plot-line-view line overlay)
                                        (when plot-thumb
                                          (google-colab--scrollbar-piece 'plot 0 plot-track plot-thumb plot)))
                              (prog1
                                  (concat (cond ((get-text-property 0 'google-colab-table line)
                                                 (google-colab--table-line-view line left width pixels table-prefix))
                                                ((and text-width (> (string-width line) text-width))
                                                 (truncate-string-to-width line text-width nil nil "…"))
                                                (t line))
                                          (when text-thumb
                                            (google-colab--scrollbar-piece 'text text-top row text-thumb nil (= text-rows 1))))
                                (when text-thumb (cl-incf text-top row)))))
                          page "\n"))
         (plot-hint (when plot
                      (let ((controls (delq nil (list (when (google-colab--plot-scrolls-p overlay 'vertical) "Shift+wheel")
                                                     (when (google-colab--plot-scrolls-p overlay 'horizontal) "Shift+sideways wheel")))))
                        (when controls
                          (propertize (concat "Plot · " (string-join controls " · ")) 'google-colab-plot-image plot)))))
         (labels (delq nil (list (when (> (length lines) count)
                                  (format "Lines %d–%d of %d · Shift+wheel" (1+ first) end (length lines)))
                                (when (and total (> total width))
                                  (format "Columns %d–%d of %d · Shift+sideways wheel" (1+ left) (+ left width) total))
                                plot-hint))))
    (overlay-put overlay 'google-colab-output-first first)
    (overlay-put overlay 'google-colab-output-text-track text-track)
    (overlay-put overlay 'google-colab-output-plot-track plot-track)
    (if labels
        (google-colab--set-output-display
         overlay text (concat "\n"
                              (when table-bar (concat table-bar "\n"))
                              (when plot-bar (concat plot-bar "\n"))
                              (propertize (string-join labels " · ") 'face '(shadow google-colab-output-face))
                              (when (and text-thumb (zerop text-rows))
                                (google-colab--scrollbar-piece 'text 0 row text-thumb nil t))
                              "\n"))
      (google-colab--set-output-display overlay (concat text "\n")))))

(defun google-colab--output-prefix-width (overlay window)
  "Return the width in WINDOW of the line prefix at OVERLAY."
  (let ((prefix (when overlay
                  (get-char-property (overlay-start overlay) 'line-prefix (overlay-buffer overlay)))))
    (if (stringp prefix)
        (if (display-graphic-p (window-frame window))
            (string-pixel-width prefix)
          (string-width prefix))
      0)))

(defun google-colab--output-window-width (window face &optional overlay)
  "Return the number of columns in FACE available to OVERLAY in WINDOW."
  (with-selected-window window
    (let* ((body (window-body-width window t))
           (gutter (if display-line-numbers (line-number-display-width 'pixels) 0))
           (prefix (google-colab--output-prefix-width overlay window))
           (column (window-font-width window face)))
      (max 1 (min (window-max-chars-per-line window face)
                  (/ (- body gutter prefix 1 (google-colab--scrollbar-gutter window)) column))))))

(defun google-colab--table-window-width (window)
  "Return the number of table columns that fit in WINDOW."
  (google-colab--output-window-width window 'fixed-pitch))

(defun google-colab--table-window (buffer)
  "Return the narrowest window showing BUFFER, or nil."
  (car (seq-sort-by #'google-colab--table-window-width #'< (get-buffer-window-list buffer nil t))))

(defun google-colab--set-table-window (overlay window)
  "Update the table viewport for OVERLAY to fit WINDOW.
Return non-nil when the display dimensions change."
  (let* ((font-window (or window (selected-window)))
         (width (if window (google-colab--output-window-width window 'fixed-pitch overlay) 80))
         (pixels (when (display-graphic-p (window-frame font-window))
                   (window-font-width font-window 'fixed-pitch)))
         (prefix (when pixels
                   (with-selected-window font-window
                     (google-colab--output-prefix-width overlay font-window)))))
    (unless (and (equal width (overlay-get overlay 'google-colab-output-table-width))
                 (equal pixels (overlay-get overlay 'google-colab-output-table-pixels))
                 (equal prefix (overlay-get overlay 'google-colab-output-table-prefix)))
      (overlay-put overlay 'google-colab-output-table-width width)
      (overlay-put overlay 'google-colab-output-table-pixels pixels)
      (overlay-put overlay 'google-colab-output-table-prefix prefix)
      (overlay-put overlay 'google-colab-output-left
                   (min (or (overlay-get overlay 'google-colab-output-left) 0)
                        (max 0 (- (overlay-get overlay 'google-colab-output-table-total) width))))
      t)))

(defun google-colab--plot-window-width (window overlay)
  "Return the horizontal space for the plot at OVERLAY in WINDOW, in pixels."
  (with-selected-window window
    (- (window-body-width window t) (if display-line-numbers (line-number-display-width 'pixels) 0)
       (google-colab--output-prefix-width overlay window) 1 (google-colab--scrollbar-gutter window))))

(defun google-colab--scrollbar-gutter (window)
  "Return the width to reserve for scrollbars in WINDOW."
  (if (and (display-graphic-p (window-frame window)) (image-type-available-p 'svg))
      (+ google-colab--scrollbar-width 4)
    0))

(defun google-colab--output-window-height (window)
  "Return the output height limit in WINDOW in pixels."
  (let ((height (window-body-height window t))
        (limit google-colab-output-max-height))
    (cond ((floatp limit) (floor (* height limit)))
          ((consp limit) (min height (* (cadr limit) (window-font-height window 'default))))
          ((integerp limit) (min height limit))
          (t height))))

(defun google-colab--set-plot-window (overlay windows height scrollbar-row)
  "Fit the plot on OVERLAY to HEIGHT in pixels and the width of WINDOWS.
Reserve SCROLLBAR-ROW pixels if the plot needs a horizontal scrollbar.
Return non-nil when the crop changes."
  (let* ((image (overlay-get overlay 'google-colab-output-plot))
         (windows (seq-filter (lambda (window) (display-images-p (window-frame window)))
                              (or windows (list (selected-window)))))
         (size (and image windows (image-size image t (window-frame (car windows)))))
         (view (when size
                 (let ((width (max 1 (min (car size)
                                          (apply #'min (mapcar (lambda (window) (google-colab--plot-window-width window overlay))
                                                               windows))))))
                   (cons width (max 1 (min (cdr size)
                                          (- height (if (< width (car size)) (or scrollbar-row 0) 0)))))))))
    (unless (and (equal size (overlay-get overlay 'google-colab-output-plot-size))
                 (equal view (overlay-get overlay 'google-colab-output-plot-view)))
      (overlay-put overlay 'google-colab-output-plot-size size)
      (overlay-put overlay 'google-colab-output-plot-view view)
      (when view
        (let ((offset (overlay-get overlay 'google-colab-output-plot-offset)))
          (google-colab--set-plot-offset overlay (car offset) (cdr offset))))
      t)))

(defun google-colab--set-output-window (overlay windows)
  "Fit OVERLAY's text and plot to WINDOWS.
Return non-nil when the text viewport or plot crop changes."
  (let* ((windows (or windows (list (selected-window))))
         (row (apply #'max (mapcar (lambda (window) (window-font-height window 'default)) windows)))
         (scrollbar-row (when (seq-every-p (lambda (window) (> (google-colab--scrollbar-gutter window) 0)) windows)
                          row))
         (width (apply #'min (mapcar (lambda (window) (google-colab--output-window-width window 'default overlay)) windows)))
         ;; Leave room for margins and the output hints.
         (total (overlay-get overlay 'google-colab-output-table-total))
         (table-bar (and scrollbar-row total (> total (overlay-get overlay 'google-colab-output-table-width))))
         (height (max row (- (apply #'min (mapcar #'google-colab--output-window-height windows))
                             (* (if table-bar 5 4) row))))
         (line-count (length (overlay-get overlay 'google-colab-output-lines)))
         (plot (overlay-get overlay 'google-colab-output-plot))
         (mixed (and plot (> line-count 1)))
         (text-height (if mixed
                          (* row (min (1- line-count) (max 1 (/ height (* 2 row)))))
                        0))
         (plot-changed (and plot (google-colab--set-plot-window overlay windows (- height text-height) scrollbar-row)))
         (plot-bar (and scrollbar-row (google-colab--plot-scrolls-p overlay 'horizontal)))
         (height (if plot-bar (max row (- height row)) height))
         (plot-height (cdr (overlay-get overlay 'google-colab-output-plot-view)))
         (count (if plot-height
                    (1+ (max 0 (/ (- height (max row plot-height)) row)))
                  (max 1 (/ height row))))
         (changed (or (not (eql count (overlay-get overlay 'google-colab-output-page-size)))
                      (not (eql width (overlay-get overlay 'google-colab-output-text-width)))
                      (not (eql scrollbar-row (overlay-get overlay 'google-colab-output-scrollbar-row))))))
    (overlay-put overlay 'google-colab-output-page-size count)
    (overlay-put overlay 'google-colab-output-text-width width)
    (overlay-put overlay 'google-colab-output-scrollbar-row scrollbar-row)
    (or changed plot-changed)))

(defun google-colab--resize-output (window)
  "Fit inline outputs to the windows showing the buffer of WINDOW."
  (with-current-buffer (window-buffer window)
    (save-restriction
      (widen)
      (let ((narrowest (google-colab--table-window (current-buffer)))
            (windows (get-buffer-window-list (current-buffer) nil t)))
        (dolist (overlay (overlays-in (point-min) (point-max)))
          (when-let ((lines (overlay-get overlay 'google-colab-output-lines)))
            (let* ((first (overlay-get overlay 'google-colab-output-first))
                   (old-count (or (overlay-get overlay 'google-colab-output-page-size) (length lines)))
                   (at-tail (>= (+ first old-count) (length lines)))
                   (table-changed (and (overlay-get overlay 'google-colab-output-table-total)
                                       (google-colab--set-table-window overlay narrowest)))
                   (window-changed (google-colab--set-output-window overlay windows)))
              (when (or table-changed window-changed)
                (google-colab--show-output-lines overlay (if at-tail (length lines) first))))))))))

(defun google-colab--render-output (overlay text)
  "Render TEXT on OVERLAY, initially showing its newest lines."
  (let* ((lines (split-string (string-remove-suffix "\n" text) "\n"))
         (table-lines (seq-filter (lambda (line) (get-text-property 0 'google-colab-table line)) lines))
         (plot (seq-some (lambda (line) (get-text-property 0 'google-colab-plot-image line)) lines))
         (buffer (overlay-buffer overlay)))
    (overlay-put overlay 'google-colab-output-table-total nil)
    (overlay-put overlay 'google-colab-output-plot plot)
    (overlay-put overlay 'google-colab-output-lines (vconcat lines))
    (with-current-buffer buffer
      (when table-lines
        (overlay-put overlay 'google-colab-output-table-total (apply #'max (mapcar #'string-width table-lines)))
        (overlay-put overlay 'google-colab-output-left 0)
        (google-colab--set-table-window overlay (google-colab--table-window buffer)))
      (when plot
        (overlay-put overlay 'google-colab-output-plot-offset '(0 . 0)))
      (google-colab--set-output-window overlay (get-buffer-window-list buffer nil t))
      (add-hook 'window-size-change-functions #'google-colab--resize-output nil t)
      (google-colab--show-output-lines overlay (length lines)))))

(defun google-colab--show-output (output plot location &optional streaming)
  "Display OUTPUT and any PLOT at LOCATION.
With STREAMING, display the newest text without formatting tables.
If STREAMING is a function, call it to capture the full streaming output."
  (when-let ((source (marker-buffer location)))
    (let* ((trimmed (string-trim output "\n+" "\n+"))
           (output (if streaming trimmed (google-colab--format-tables trimmed)))
           (image (when (and plot (> (file-attribute-size (file-attributes plot)) 0))
                    (with-temp-buffer
                      (set-buffer-multibyte nil)
                      (insert-file-contents-literally plot)
                      (create-image (buffer-string) nil t :scale 1.0))))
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
                (when (functionp streaming)
                  (overlay-put overlay 'google-colab-output-snapshot streaming))
                (overlay-put overlay 'google-colab-output-at-end (eobp))
                (google-colab--render-output overlay text)))))))))

(provide 'google-colab-output)
;;; google-colab-output.el ends here
