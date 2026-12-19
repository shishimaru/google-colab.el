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

(defvar google-colab--output-map)
(defvar google-colab--long-output-map)

(defface google-colab-output-face
  '((((class color) (background dark)) :background "gray20" :foreground "gainsboro" :extend t)
    (((class color) (background light)) :background "gray90" :foreground "gray15" :extend t)
    (t :extend t))
  "Face for inline Colab cell output."
  :group 'google-colab)

(defconst google-colab--output-properties '(google-colab-output my-colab-output my-colab-plot))
(defconst google-colab--output-visible-lines 20
  "Number of lines shown at once for long inline output.")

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
                  (while (and (car lines)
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
      (seq-doseq (line lines)
        (let ((start (point))
              (image (get-text-property 0 'google-colab-plot-image line)))
          (insert (substring-no-properties line))
          (when (get-text-property 0 'google-colab-table line)
            (put-text-property start (point) 'face 'fixed-pitch))
          (when (and image (display-images-p))
            (put-text-property start (point) 'display image)))
        (insert "\n")))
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
        (with-current-buffer buffer
          (google-colab--insert-full-output overlay)
          (goto-char (point-min))
          (google-colab-output-view-mode)
          (set-buffer-modified-p nil))
        (pop-to-buffer buffer '(display-buffer-same-window))))))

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
         (long (or (> (length (overlay-get overlay 'google-colab-output-lines)) google-colab--output-visible-lines)
                   (google-colab--plot-scrolls-p overlay 'vertical)))
         (footer (concat footer
                         (unless (string-suffix-p "\n" (or footer text)) "\n")
                         (propertize "Double-click for full output\n" 'face '(shadow google-colab-output-face))))
         (display (concat prefix text footer
                          (when (overlay-get overlay 'google-colab-output-at-end)
                            (propertize "\n" 'face margin-face)))))
    (put-text-property 0 1 'cursor t display)
    (add-text-properties (length prefix) (+ limit (length footer))
                         (list 'keymap (if long google-colab--long-output-map google-colab--output-map)
                               'google-colab-output-overlay overlay
                               'help-echo "Double-click for full output. Drag to select, then M-w to copy.")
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
  "<double-down-mouse-1>" #'ignore
  "<double-mouse-1>" #'google-colab--open-output-view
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
  "Render TEXT on OVERLAY, initially showing its newest lines."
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
          (google-colab--show-output-lines
           overlay (max 0 (- (length lines) google-colab--output-visible-lines))))
      (overlay-put overlay 'google-colab-output-lines nil)
      (google-colab--set-output-display overlay text))))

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
                (when (functionp streaming)
                  (overlay-put overlay 'google-colab-output-snapshot streaming))
                (overlay-put overlay 'google-colab-output-at-end (eobp))
                (google-colab--render-output overlay text)))))))))

(provide 'google-colab-output)
;;; google-colab-output.el ends here
