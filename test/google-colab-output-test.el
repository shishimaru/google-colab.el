;;; google-colab-output-test.el --- Inline output tests  -*- lexical-binding: t; -*-

;;; Commentary:
;; Run with make test.

;;; Code:

(require 'ert)
(require 'google-colab)

(ert-deftest google-colab-test-table-aligns-wide-and-wrapped-rows ()
  (let* ((output (concat "before\n | name | sales\n---|---|---\n"
                         "0 | 月曜日\n午後 | 12\n1 | 火 | 3\nafter\n"))
         (lines (split-string (google-colab--format-tables output) "\n"))
         (widths (mapcar #'string-width (seq-subseq lines 1 5))))
    (should (equal (car lines) "before"))
    (should (string-match-p "月曜日 午後 | 12" (nth 3 lines)))
    (should (string-match-p "火 .*| 3" (nth 4 lines)))
    (should (equal (nth 5 lines) "after"))
    (should (seq-every-p (lambda (width) (= width (car widths))) widths))
    (should (= (get-text-property 0 'google-colab-table (nth 3 lines)) (car widths)))))

(ert-deftest google-colab-test-table-joins-a-wrap-before-the-first-column-separator ()
  (let* ((output "index | name | value\n---|---|---\n01234567890\n | wrapped | 12\n1 | done | 3")
         (lines (split-string (google-colab--format-tables output) "\n")))
    (should (= (length lines) 4))
    (should (string-match-p "^| 01234567890 | wrapped | 12" (nth 2 lines)))
    (should (get-text-property 0 'google-colab-table (nth 3 lines)))))

(ert-deftest google-colab-test-table-leaves-incomplete-results-readable ()
  (let ((output "index | name | value\n---|---|---\n0 | partial\nordinary output\n1 | done | 3"))
    (should (equal (google-colab--format-tables output) output))))

(ert-deftest google-colab-test-output-pages-start-at-tail-and-retain-earlier-lines ()
  (with-temp-buffer
    (insert "print('result')")
    (let ((location (copy-marker (point-max)))
          (text (mapconcat (lambda (line) (format "line-%02d!" line)) (number-sequence 1 35) "\n")))
      (google-colab--show-output text nil location)
      (set-marker location nil)
      (let ((overlay (seq-find (lambda (overlay) (overlay-get overlay 'google-colab-output))
                               (overlays-in (point-min) (point-max)))))
        (should (= (overlay-get overlay 'google-colab-output-first) 15))
        (should (string-match-p "line-35!" (overlay-get overlay 'after-string)))
        (should-not (string-match-p "line-01!" (overlay-get overlay 'after-string)))
        (google-colab--show-output-lines overlay 0)
        (should (string-match-p "line-01!" (overlay-get overlay 'after-string)))
        (should-not (string-match-p "line-35!" (overlay-get overlay 'after-string)))))))

(ert-deftest google-colab-test-output-clear-one-cell-and-all ()
  (with-temp-buffer
    (let ((python-indent-guess-indent-offset nil))
      (python-mode))
    (insert "# %% First\nprint(1)\n# %% Second\nprint(2)")
    (goto-char (point-min))
    (let ((first (copy-marker (cdr (google-colab--cell-bounds))))
          (last (copy-marker (point-max))))
      (google-colab--show-output "first" nil first)
      (google-colab--show-output "second" nil last)
      (google-colab-clear-cell-output)
      (let ((outputs (seq-filter (lambda (overlay) (overlay-get overlay 'google-colab-output))
                                 (overlays-in (point-min) (point-max)))))
        (should (= (length outputs) 1))
        (should (string-match-p "second" (overlay-get (car outputs) 'after-string))))
      (google-colab-clear-output)
      (should-not (seq-some (lambda (overlay) (overlay-get overlay 'google-colab-output))
                            (overlays-in (point-min) (point-max)))))))

(ert-deftest google-colab-test-plot-crop-clamps-both-offsets ()
  (with-temp-buffer
    (let ((overlay (make-overlay (point) (point)))
          (image '(image :type png :data "fixture")))
      (overlay-put overlay 'google-colab-output-plot image)
      (overlay-put overlay 'google-colab-output-plot-size '(900 . 600))
      (overlay-put overlay 'google-colab-output-plot-view '(400 . 250))
      (should (google-colab--plot-scrolls-p overlay 'horizontal))
      (should (google-colab--plot-scrolls-p overlay 'vertical))
      (should (google-colab--set-plot-offset overlay 700 -10))
      (should (equal (overlay-get overlay 'google-colab-output-plot-offset) '(500 . 0)))
      (google-colab--set-plot-offset overlay 5 700)
      (should (equal (get-text-property
                      0 'display (google-colab--plot-line-view
                                  (propertize "[plot]" 'google-colab-plot-image image) overlay))
                     (list '(slice 5 350 400 250) image))))))

;;; google-colab-output-test.el ends here
