# Google Colab mode test plan

Run `make test` from the package directory. Set `EMACS` to a specific Emacs
binary to repeat the suite on another supported version. The suite uses
temporary buffers, local fixtures, and simulated CLI responses. It requires no
Colab account.

The [GitHub Actions workflow](../.github/workflows/test.yml) runs the same suite
on Ubuntu 24.04 for pushes to `master` and for pull requests.

## Automated checks

| Area                        | Cases                                                                                                                       | Expected result                                                                                  | Test program                                                                       |
|-----------------------------|-----------------------------------------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------|
| Cell parsing and navigation | Unmarked preamble, named and unnamed cells, nested headings, duplicate titles, and markers inside Python strings            | Navigation and Imenu find real cells in source order and respect the hierarchy                   | [UI tests](google-colab-ui-test.el)                                                |
| Folding and editing         | Expanded, folded, and titles-only sections. Rename, insert, split, join, delete, move, promote, demote, undo, and redo      | Text, cursor, folds, guides, result badges, and output agree with the edited structure           | [UI tests](google-colab-ui-test.el)                                                |
| Execution                   | Single cells, selections, section batches, before/below/all, FIFO, and edits to queued cells                                | Only selected work runs, in submission order, and invalidated entries stop the queue             | [UI tests](google-colab-ui-test.el), [runtime tests](google-colab-runtime-test.el) |
| Interrupt and status        | Success, errors, rejected and accepted interrupts, and interruption during local package setup                              | Cells and section headings show the correct transient and final state                            | [UI tests](google-colab-ui-test.el)                                                |
| Inline results              | Plain text, wide and wrapped tables, long output pages, plot crop bounds, and clearing one or all results                   | Output stays with its cell, table rows stay aligned, and view offsets stay within bounds         | [Output tests](google-colab-output-test.el), [UI tests](google-colab-ui-test.el)   |
| CLI and sessions            | Stream chunks, ANSI and CLI notices, Python directives, session names and status parsing, kernel restart, and local imports | CLI output is clean, directives keep source files valid Python, and session state stays isolated | [Runtime tests](google-colab-runtime-test.el)                                      |
| Performance                 | Named-cell highlighting and a one-character edit in 10,000 lines of code                                                    | Heading lookup is reused and the edit avoids a Colab-wide font-lock flush                        | [UI tests](google-colab-ui-test.el)                                                |

For a focused run, load the relevant test program with `emacs -Q --batch -L . -l test/FILE.el` and evaluate `(ert-run-tests-batch-and-exit "REGEXP")`.

## Live smoke checks

Use a scratch Python file and a disposable Colab session. In graphical Emacs,
check the fringe badge for success and a Python exception, the final lines of
streaming output, Shift+wheel on long output, and horizontal scrolling on a wide
table and plot. Check that closing the scratch buffer leaves the session
available, restarting clears badges, and shutdown releases the runtime.

For optional integrations, use an account and runtime intended for
testing. Verify that Drive mount displays the authorization prompt, Google Cloud
sign-in opens the browser and reports completion after minibuffer entry, and
desktop notifications arrive while Emacs is unfocused.
