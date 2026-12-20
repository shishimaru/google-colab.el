;;; google-colab-runtime-test.el --- Execution and session tests  -*- lexical-binding: t; -*-

;;; Commentary:
;; Run with make test. CLI processes and responses are simulated locally.

;;; Code:

(require 'ert)
(require 'google-colab)
(require 'python)

(ert-deftest google-colab-test-directives-respect-python-string-boundaries ()
  (with-temp-buffer
    (let ((python-indent-guess-indent-offset nil))
      (python-mode))
    (insert "\n# %%time\n# !pip install -q example\n# !pwd\n"
            "value = '''\n# !ls\n# %%time\n'''\n")
    (let ((source (buffer-string)))
      (should (equal (google-colab--python-code (point-min) (point-max))
                     (concat "\n%%time\n%pip install -q example\n!pwd\n"
                             "value = '''\n# !ls\n# %%time\n'''\n")))
      (should (equal (buffer-string) source)))
    (goto-char (point-max))
    (insert "# %%time\n")
    (should-error (google-colab--python-code (point-min) (point-max)) :type 'user-error)))

(ert-deftest google-colab-test-execution-error-recognizes-ipython-syntax-traceback ()
  (dolist (output '("  Cell In[3], line 1\n    sleep(10)x\n             ^\nSyntaxError: invalid syntax\n"
                    "  File \"<ipython-input-3>\", line 1\n    sleep(10)x\n             ^\nSyntaxError: invalid syntax\n"
                    "-------\nNameError                                 Traceback (most recent call last)\nNameError: bad"
                    "Traceback (most recent call last):\n  File \"main.py\", line 1\nValueError: bad\n"))
    (should (google-colab--execution-error-p output)))
  (should-not (google-colab--execution-error-p "SyntaxError: example text printed by a successful cell")))

(ert-deftest google-colab-test-execution-timeout-is-forwarded-only-to-exec ()
  (let ((google-colab-session-name "timeout-test")
        (process (make-pipe-process :name "colab-timeout-test" :noquery t))
        (inhibit-message t)
        command-line)
    (unwind-protect
        (cl-letf (((symbol-function 'executable-find) (lambda (&rest _) "/mock/colab"))
                  ((symbol-function 'make-process)
                   (lambda (&rest arguments)
                     (setq command-line (plist-get arguments :command))
                     process)))
          (pcase-dolist (`(,timeout ,command ,expected)
                         '((nil "exec" nil) (0 "exec" ("--timeout" "0"))
                           (90.5 "exec" ("--timeout" "90.5")) (90 "new" nil)))
            (let ((google-colab-execution-timeout timeout))
              (google-colab--run command nil "Testing timeout" #'ignore)
              (should (equal command-line (append (list "colab" command "-s" "timeout-test") expected)))))
          (let ((google-colab-execution-timeout -1))
            (should-error (google-colab--run "exec" nil "Testing timeout" #'ignore) :type 'user-error)))
      (delete-process process))))

(ert-deftest google-colab-test-streaming-coalesces-chunks-and-filters-cli-output ()
  (with-temp-buffer
    (insert "print('done')")
    (let ((process (make-pipe-process :name "colab-stream-test" :noquery t))
          (google-colab-output-max-height nil)
          (location (copy-marker (point-max)))
          scheduled)
      (unwind-protect
          (progn
            (process-put process 'google-colab-location location)
            (cl-letf (((symbol-function 'run-at-time)
                       (lambda (_delay _repeat function &rest args)
                         (push (cons function args) scheduled) t)))
              (google-colab--filter process "first\n[colab] Run 'colab update' to update.\n\e[0")
              (google-colab--filter process ";32mdone\e[0m\n"))
            (should (= (length scheduled) 1))
            (should (equal (google-colab--output process) "first\ndone\n"))
            (should (equal (google-colab--output process 5) "done\n"))
            (should (equal (google-colab--output process 14) "first\ndone\n"))
            (apply (caar scheduled) (cdar scheduled))
            (should-not (process-get process 'google-colab-output-timer))
            (let ((overlay (seq-find (lambda (overlay) (overlay-get overlay 'google-colab-output))
                                     (overlays-in (point-min) (point-max)))))
              (should (string-match-p "first\ndone" (overlay-get overlay 'after-string)))))
        (set-marker location nil)
        (delete-process process)))))

(ert-deftest google-colab-test-streaming-ansi-state-is-per-process ()
  (let ((first (make-pipe-process :name "colab-ansi-first" :noquery t))
        (second (make-pipe-process :name "colab-ansi-second" :noquery t)))
    (unwind-protect
        (progn
          (google-colab--filter first "first\e[0")
          (google-colab--filter second "middle")
          (google-colab--filter first ";32m last\e[0m")
          (should (equal (google-colab--output first) "first last"))
          (should (equal (google-colab--output second) "middle")))
      (delete-process first)
      (delete-process second))))

(ert-deftest google-colab-test-session-status-parses-different-cli-states ()
  (should (equal (google-colab--read-session-info
                  t "Session: test | Hardware: T4 | Shape: Standard | Status: IDLE")
                 '("Connected" "T4" "Idle")))
  (should (equal (google-colab--read-session-info
                  t "Session: test | Hardware: A100 | Shape: High-RAM | Status: BUSY")
                 '("Connected" "A100 High-RAM" "Running")))
  (should (equal (google-colab--read-session-info nil "[colab] Session 'test' not found.\n")
                 '("Offline" nil nil)))
  (should (equal (google-colab--read-session-info nil "Connection failed\n")
                 '("Unavailable" nil nil))))

(ert-deftest google-colab-test-session-defaults-are-isolated-and-restorable ()
  (let ((first (with-temp-buffer
                 (setq buffer-file-name "/project-a/Study.py")
                 (google-colab--session-name)))
        (inhibit-message t))
    (with-temp-buffer
      (setq buffer-file-name "/project-b/Study.py")
      (let ((second (google-colab--session-name)))
        (should-not (equal first second))
        (google-colab-use-session first)
        (should (equal (google-colab--session-name) first))
        (google-colab-use-session "")
        (should (equal (google-colab--session-name) second))))))

(ert-deftest google-colab-test-queue-runs-in-submission-order-per-session ()
  (let ((google-colab--queues (make-hash-table :test 'equal))
        (inhibit-message t)
        started)
    (with-temp-buffer
      (setq-local google-colab-session-name "fifo-one")
      (insert "# %% First\nprint(1)\n# %% Second\nprint(2)\n")
      (puthash google-colab-session-name nil google-colab--queues)
      (goto-char (point-min))
      (google-colab-run-cell)
      (google-colab-next-cell)
      (google-colab-run-cell)
      (with-temp-buffer
        (setq-local google-colab-session-name "fifo-two")
        (insert "# %% Other\nprint(3)\n")
        (puthash google-colab-session-name nil google-colab--queues)
        (goto-char (point-min))
        (google-colab-run-cell)
        (cl-letf (((symbol-function 'google-colab--send-code)
                   (lambda (code &rest _)
                     (push (cons google-colab-session-name (string-trim code)) started))))
          (google-colab--run-next "fifo-one")
          (google-colab--run-next "fifo-two")
          (google-colab--run-next "fifo-one")
          (google-colab--run-next "fifo-two")
          (google-colab--run-next "fifo-one"))
        (should (equal (nreverse started)
                       '(("fifo-one" . "print(1)") ("fifo-two" . "print(3)") ("fifo-one" . "print(2)"))))
        (should (= (hash-table-count google-colab--queues) 0))))))

(ert-deftest google-colab-test-restart-clears-only-the-selected-session ()
  (let ((local-command (executable-find "cat"))
        (google-colab--queues (make-hash-table :test 'equal))
        (google-colab--last-cells (make-hash-table :test 'equal))
        (google-colab--local-package-setups (make-hash-table :test 'equal))
        (make (symbol-function 'make-process))
        (inhibit-message t)
        process arguments)
    (skip-unless local-command)
    (with-temp-buffer
      (insert "# %% A\nprint(1)\n# %% B\nprint(2)\n")
      (let ((google-colab-session-name "restart-test")
            (first (google-colab--cell-status-overlay (point-min) "restart-test"))
            (second (google-colab--cell-status-overlay
                     (save-excursion (goto-char (point-min)) (forward-line 2) (point)) "other-test")))
        (google-colab--set-cell-status first 'success)
        (google-colab--set-cell-status second 'failed)
        (puthash "restart-test" (copy-marker (point-min)) google-colab--last-cells)
        (puthash "restart-test" 'setup google-colab--local-package-setups)
        (cl-letf (((symbol-function 'executable-find) (lambda (&rest _) local-command))
                  ((symbol-function 'google-colab--refresh-mode-line) #'ignore)
                  ((symbol-function 'make-process)
                   (lambda (&rest spec)
                     (setq arguments (plist-get spec :command)
                           process (apply make (plist-put spec :command (list local-command)))))))
          (google-colab-restart-session)
          (let ((deadline (+ (float-time) 3)))
            (while (and (overlay-buffer first) (< (float-time) deadline))
              (accept-process-output process 0.05))))
        (should (equal arguments '("colab" "restart-kernel" "-s" "restart-test")))
        (should-not (overlay-buffer first))
        (should (eq (overlay-get second 'google-colab-cell-state) 'failed))
        (should (overlay-buffer second))
        (should-not (gethash "restart-test" google-colab--last-cells))
        (should-not (gethash "restart-test" google-colab--local-package-setups))))))

(ert-deftest google-colab-test-local-imports-discover-real-python-files ()
  (skip-unless (executable-find "python3"))
  (let ((root (make-temp-file "google-colab-import-test-" t)))
    (unwind-protect
        (let* ((nested (expand-file-name "package/sub/module.py" root))
               (single (expand-file-name "helper.py" root))
               (ignored (expand-file-name "ignored.py" root)))
          (make-directory (file-name-directory nested) t)
          (with-temp-file nested (insert "answer = 42\n"))
          (with-temp-file single (insert "value = 1\n"))
          (with-temp-file ignored (insert "value = 2\n"))
          (should (equal (google-colab--local-import-packages
                          root "from package.sub import module\nimport helper\n# import ignored\n")
                         '("package" "helper.py")))
          (should (equal (sort (google-colab--local-package-files root '("package" "helper.py")) #'string<)
                         (list single nested)))
          (should-not (google-colab--local-import-packages root "a = 'import ignored'\n")))
      (delete-directory root t))))

;;; google-colab-runtime-test.el ends here
