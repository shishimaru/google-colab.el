# google-colab.el

Run `# %%` cells in regular Python files on Google Colab from Emacs.
`google-colab-mode` sends each cell to its Colab runtime and displays text,
tables, and static plots beneath the cell.  The results are Emacs overlays and
do not become part of the Python file.

<img src="https://colab.research.google.com/img/colab_favicon_256px.png"
     alt="Google Colab" width="32"> Works with Google Colab

![Overview of Google Colab mode in Emacs](demo/screenshot.png)


## Demo how it works

https://github.com/user-attachments/assets/d55bb351-277f-44b7-96a7-6417e8fe3899

## Installation

- Emacs 29.1 or newer.
- The [Google Colab
  CLI](https://github.com/googlecolab/google-colab-cli#installation) installed
  locally. In Emacs, `M-: (executable-find "colab") RET` should return its path.
- The Emacs [websocket](https://elpa.gnu.org/packages/websocket.html) package,
  version 1.16 or newer, for Google Cloud sign-in from Emacs. Package
  installation handles this dependency automatically.

Once `google-colab` is available on [MELPA](https://melpa.org/), install it with
`M-x package-install RET google-colab RET`.  To use a local checkout, put the
directory containing `google-colab.el` and `google-colab-output.el` on your load path.

```emacs-lisp
(add-to-list 'load-path "/path/to/google-colab")
(require 'google-colab)
```

## Quick start

1. In a terminal, run `colab sessions` and complete the CLI sign-in if prompted.
2. Open a Python file in Emacs and run `M-x google-colab-mode`.
3. Run `M-x google-colab-start-session` to start a CPU runtime for the file. Use
   `C-u M-x google-colab-start-session` to choose a GPU model, subject to your
   Colab account's availability.
4. Put point on the `# %%` line or anywhere inside the cell and run `M-x
   google-colab-run-cell`.

```python
# %%
print(1 + 2)

# %%
import pandas as pd

sales = pd.DataFrame({"day": ["Mon", "Tue", "Wed"], "sales": [1, 3, 2]})
display(sales)

# %%
import matplotlib.pyplot as plt

plt.plot(sales["day"], sales["sales"], marker="o")
plt.ylabel("Sales")
plt.show()
```

Run the second cell before the third so that `sales` is defined in the runtime.

### Cell status

Cell status indicators appear in the left fringe by default. They show `…`
while queued or running, `✓` on success, `✗` on failure, and `■` after an
interrupt. Each cell shows its own result. Hover over an
indicator for details.
Set `google-colab-cell-status-in-fringe` to `nil` to show the indicators
beside the cell separator. Windows without a usable fringe show them inline.

While a cell is running, you can submit more cells or selections with the usual
run commands. Each session runs its queue in submission order. An execution
error, an interrupt, or a change to queued code stops the remaining runs for
that session.

Customize `google-colab-execution-timeout` to set how many seconds the CLI
waits without output. The default `nil` follows the CLI setting. Use `0`
to disable the timeout.

```emacs-lisp
(setq google-colab-execution-timeout 120)
```

### Mode-line status

The mode line shows the compute unit balance and hourly usage
rate when available, for example `Colab:✓/T4/CU12(1.8/hr)`. The Colab label and
runtime icon use the theme's success color when online. The icon shows `✓` while
idle, `…` while a cell is running, and a muted `○` when offline. Hover over the
mode line for the full status names, session name, queue length, and usage rate
when available. Click the icon to jump to the last cell or selection started
in that session.

Customize `google-colab-mode-line-connected-face` to change the connected color.
The offline label uses the standard mode-line color.

Use `M-x customize-option RET google-colab-mode-line-status-symbols RET` to
change individual icons. Each override can be a character or a string.
Unspecified statuses use their defaults.

```emacs-lisp
(setq google-colab-mode-line-status-symbols
      '(("Idle" . ?·)
        ("Running" . "Run")))
```

![Colab session status in the Emacs mode line](demo/modeline.png)

### Desktop notifications

Desktop notifications are enabled by default when a run finishes or fails
while Emacs is unfocused or the pointer is outside Emacs. The default uses
Dunst's `dunstify` if available and falls back to `notify-send`.

Set `google-colab-notify-on-completion` to `nil` to turn notifications off.
Customize `google-colab-notification-command` to use another command. For example,
`'("notify-send" "-a" "Google Colab" "--")` uses the desktop's active notification daemon.

### Inline results

Text output streams inline as Colab sends it while the cell runs. Tables and
plots are formatted when the run finishes.

In `M-x customize-group RET google-colab RET`, set
`google-colab-output-max-height` to set the height available to inline output.
Text, tables, and plots share that space. Set a fraction of the window height,
a positive integer in pixels, or a line count such as `'(lines 20)`, including
margins and hints. Use `1.0` to fit the output to the window height.
Double-click a result to see the full output.

The mouse wheel scrolls the Python buffer even when the pointer is over a
result. Hold Shift while scrolling to move through a long result in place.
In graphical Emacs with SVG support, click or drag the scrollbar on the right
of a long result or below a wide table or plot.
Tables show one line per row. Hold Shift and scroll sideways to see more of a
wide table or plot. Hold Shift and scroll up or down to see more of a tall plot.
Drag across text in an inline result and press `M-w` to copy the selection.
Double-click a result to open its full output in a temporary buffer.
Press Escape to close it and return to the Python buffer.

## Sections

Write the section title on the separator, such as `# %% # Setup`. Use `#`
for a top-level section, `##` for a subsection, and more hashes for deeper
levels. Put optional notes, Python code, or Colab directives directly below
the heading. Titles use a size based on their level. A separator such as
`# %% Load data` names a code cell.

Start any marked cell with a standalone `"""` or `'''` block to add a
Markdown note. This works under section separators, unnamed code separators
such as `# %%`, and named ones such as `# %% Load data`. Markdown headings
from `#` through `######` use sizes based on their level and stay inside the
note.

With [Markdown mode](https://jblevins.org/projects/markdown-mode/) installed,
Colab styles bold, italics, links, inline code, and Setext headings underlined
with `===` or `---`. Inside a pipe table in a note, `Tab` aligns the columns
and moves to the next field.

Markdown web links such as `[Model card](https://example.org/model)` display
only the label. Click the label or press `RET` to open the link, or hover to
see its URL. Use `M-x google-colab-toggle-note-link-markup` to edit the
underlying Markdown.

Images in notes appear automatically in graphical Emacs. Use
`![Alt text](images/chart.png)` or a public HTTPS image URL.
Use `M-x google-colab-toggle-note-images` to hide or show images in the current
note, or customize `google-colab-show-note-images` to turn off automatic display.

```python
# %% # Prepare data
"""
# Data source
Use the Drive export for the latest training data.
"""

# %% ## Training data

# %% Load training data
import pandas as pd

train = pd.read_csv("training.csv")

# %% ### Validate training data

# %% Count missing values
print(train.isna().sum())

# %% #### Column types

# %% Show column types
print(train.dtypes)

# %% ## Test data

# %% Load test data
test = pd.read_csv("test.csv")

# %% # Compare datasets

# %% Compare row counts
print(len(train), len(test))
```

Imenu shows the same hierarchy in file order:

```text
Prepare data
  Training data
    Load training data
    Validate training data
      Count missing values
      Column types
        Show column types
  Test data
    Load test data
Compare datasets
  Compare row counts
```

Use `M-x google-colab-imenu-section` to jump to a section heading or a named
code cell such as `# %% Load training data`. Entries appear in file order,
with indentation for subsections and the named cells they contain. The picker
selects the named cell or section at point. In an unnamed cell, it selects
the containing section. It uses
built-in Emacs completion by default. If you have Helm installed, set
`google-colab-section-picker` to `helm` to open a Helm results window.

Use `M-x google-colab-toggle-section` to cycle the current section like Tab,
or `M-x google-colab-toggle-all-sections` to toggle folding across the file.
Use `R` to run a section and its descendants in any fold view. The heading
shows the batch's progress and its final success or failure. Run Cell
executes only the focused cell.

## Keyboard shortcuts

Org-style speed keys are enabled by default. To disable them, set
`google-colab-use-speed-keys` to `nil`.

Place point on the first `#` of a `# %%` marker to use these keys. The Tab
shortcuts also work on the section title or fold ellipsis.
Press `?` on the marker to show the speed keys in the minibuffer. Customize
`google-colab-speed-key-face` to change the key color.

| Key | Action |
| --- | --- |
| `n` / `p` | Go to the next or previous visible cell. |
| `f` | Move to the next visible cell or heading at the same level. |
| `b` | Move to the previous visible cell or heading at the same level. |
| `u` | From a code cell, go to its enclosing section. From a section, go to its parent. |
| `N` / `P`, Shift+Down / Shift+Up | Move code cells within their section, or move a whole section among its siblings. |
| `d` | Delete the current cell or whole section in any fold view and save its source in the kill ring. |
| `r` | Run only the focused cell and advance to the next cell in source order. |
| `R` | Run the current section and all its descendants. |
| `i` | Interrupt the current execution. |
| `q` | Clear the current cell's inline output. |
| Tab | Cycle a section through folded, separators and titles only, and fully open. From a code cell marker, toggle its body and output. |
| Shift+Tab | Cycle the buffer through folded, titles and separators only, and fully open. Standalone cells fold and open with the rest of the buffer. |
| Shift+Left / Shift+Right | Promote or demote the current section and its descendants in any fold view. |

Sections without child cells skip the titles-only step. In a parent's
titles-only view, Tab can expand a subsection on its own.

Sections show nesting guides in the titles-only and fully expanded views.
Guide indentation follows the number of hashes in each heading. The default
color is `gray30`.
Change it with `M-x customize-face RET google-colab-preview-guide-face RET`.
Inside a code cell, Tab folds or unfolds only from the `# %%` marker line.

Bindings you add to `google-colab-mode-map` take precedence over speed keys.

```emacs-lisp
(with-eval-after-load 'google-colab
  (keymap-set google-colab-mode-map "C-M-n" #'google-colab-next-cell)
  (keymap-set google-colab-mode-map "C-M-p" #'google-colab-previous-cell)
  (keymap-set google-colab-mode-map "C-M-i" #'google-colab-interrupt)
  (keymap-set google-colab-mode-map "C-M-<down>" #'google-colab-move-cell-next)
  (keymap-set google-colab-mode-map "C-M-<up>" #'google-colab-move-cell-previous)
  (keymap-set google-colab-mode-map "C-M--" #'google-colab-split-cell)
  (keymap-set google-colab-mode-map "C-<return>" #'google-colab-run-cell)
  (keymap-set google-colab-mode-map "C-c C-c" #'google-colab-run-cell)
  (keymap-set google-colab-mode-map "M-<return>" #'google-colab-run-cell-and-insert)
  (keymap-set google-colab-mode-map "S-<return>" #'google-colab-run-cell-and-next)
  (keymap-set google-colab-mode-map "C-S-<return>" #'google-colab-run-selection)
  (keymap-set google-colab-mode-map "C-<f8>" #'google-colab-run-cells-before)
  (keymap-set google-colab-mode-map "C-<f10>" #'google-colab-run-cells-below)
  (keymap-set google-colab-mode-map "<f12>" #'google-colab-run-all-cells)
  (keymap-set google-colab-mode-map "C-c q" #'google-colab-clear-cell-output)
  (keymap-set google-colab-mode-map "C-c Q" #'google-colab-clear-output))
```

Use `M-x customize-group RET google-colab RET` to customize the mode, including
the `google-colab-cell-separator-face` and `google-colab-output-face` faces.
Separator backgrounds are blue while running, green for success, and red for
failure. Interrupted cells use the default separator background.
Customize the corresponding faces in the `google-colab` group to change these
colors.

## Commands

Run these commands with `M-x` or bind them in `google-colab-mode-map`.

### Running cells

| Command | Action |
| --- | --- |
| `google-colab-run-cell` | Run only the focused cell and leave point in place. |
| `google-colab-run-selection` | Run the active region. |
| `google-colab-run-cell-and-next` | Run only the focused cell and advance to the next cell, like `r`. |
| `google-colab-run-cell-and-insert` | Run only the focused cell, then insert a blank cell immediately after it. |
| `google-colab-run-cells-before` | Run code cells and text-only sections above the current cell in order. |
| `google-colab-run-cells-below` | Run code cells and text-only sections from the current cell onward. |
| `google-colab-run-section` | Run the current or enclosing section and its descendants in any fold view. |
| `google-colab-run-all-cells` | Run all nonempty code cells and text-only sections in the accessible part of the buffer in order. |
| `google-colab-interrupt` | Interrupt the running cell and stop any queued cells. During Google Cloud sign-in, cancel the pending sign-in instead. |

### Navigation, editing, and output

| Command | Action |
| --- | --- |
| `google-colab-next-cell` | Move point to the next cell marker. |
| `google-colab-previous-cell` | Move point to the start of the previous cell. |
| `google-colab-imenu-section` | Jump to a section heading or named code cell. |
| `google-colab-up-element` | Jump to the current cell separator. From the separator, jump to the parent section. |
| `google-colab-up-section` | Jump to the enclosing section from a code cell, or to the parent from a section heading. |
| `google-colab-next-sibling-section` | Move to the next visible cell or heading at the same level. |
| `google-colab-previous-sibling-section` | Move to the previous visible cell or heading at the same level. |
| `google-colab-toggle-section` | Cycle a section or toggle a code cell body, like Tab. |
| `google-colab-toggle-all-sections` | Cycle folding for all sections and standalone marked cells. |
| `google-colab-toggle-note-images` | Show or hide images in the current cell note. |
| `google-colab-toggle-note-link-markup` | Show or hide the Markdown source for labeled links in the current buffer. |
| `google-colab-promote-section` | Decrease the level of the section and its descendants. |
| `google-colab-demote-section` | Increase the level of the section and its descendants. |
| `google-colab-move-cell-next` | Move cells down within their section, or move a section after its next sibling. |
| `google-colab-move-cell-previous` | Move cells up within their section, or move a section before its previous sibling. |
| `google-colab-delete-cell` | Delete the current cell or the whole section at its heading and save its source in the kill ring. |
| `google-colab-insert-code-cell` | Insert a blank code cell immediately after the focused cell. |
| `google-colab-insert-section` | Insert a section immediately after the focused cell. Use a numeric prefix to choose the heading level. |
| `google-colab-split-cell` | Insert a cell separator at point and move into the new cell. |
| `google-colab-clear-cell-output` | Clear the inline result of the current cell. |
| `google-colab-clear-output` | Clear all inline results in the current buffer. |

### Mode, sessions, and authentication

| Command | Action |
| --- | --- |
| `google-colab-mode` | Toggle Colab keybindings, cell marker highlighting, and mode-line status in the current buffer. |
| `google-colab-start-session` | Start a CPU session. With `C-u`, prompt for a GPU model. |
| `google-colab-restart-session` | Restart the Python kernel and reset cell status badges while keeping the runtime and its files. |
| `google-colab-shutdown-session` | Cancel running and queued cells, then stop the session and release its runtime. |
| `google-colab-session-status` | Show the current session’s status and hardware in the echo area. |
| `google-colab-list-sessions` | Run `colab sessions` and show active sessions in a read-only buffer. |
| `google-colab-show-session-name` | Show the current buffer’s session name in the echo area. |
| `google-colab-use-session` | Set a session name for the current buffer. Press Enter with the input empty to restore the file-specific default. |
| `google-colab-drivemount` | Mount Google Drive at `/content/drive` in the current runtime. Follow the prompts in the Emacs terminal. |
| `google-colab-auth` | Authenticate the current runtime for Google Cloud. Approve sign-in in the browser and enter the code in the Emacs minibuffer. |

## Shell commands and timing

Use `# !command` for a shell command on the Colab runtime. The `# !pip install` form
installs packages into the notebook kernel's Python environment.  Place `# %%time`
on the first nonblank line after a cell marker to time that cell. These
directives are comments in regular Python.

```python
# %%
# !pip install matplotlib-fontja
import matplotlib_fontja

# %%
# %%time
sum(range(100000))
```

## Local Python packages

If your notebook's `.py` file imports local python files like ./test/util.py,
use a normal import in the cell. Automatic discovery uses local `python3` and
requires no Emacs configuration.

```python
# %%
from test.util import add

add(1, 2)
```

Before the first cell that imports a local module or package, Emacs sends its
`.py` source files to that Colab kernel using `colab exec -f`. After editing
those files, **restart** the kernel to load a fresh copy.

For dynamic imports or dependencies that the cell does not import directly,
you can list additional paths in `google-colab-local-packages`. Paths are
relative to the notebook's `.py` file.

## Sessions, Drive, and Google Cloud

Each file gets its own session name by default. Run
`M-x google-colab-show-session-name` to see which session the current buffer uses.
Run `M-x google-colab-list-sessions` to see all active sessions.
Closing a Python buffer leaves its runtime allocated. Run
`M-x google-colab-shutdown-session` to release it, or
`M-x google-colab-restart-session` to restart the Python kernel.

### Choosing a session

Run `M-x google-colab-use-session` from the Python buffer and enter a session name.

- **Reuse an existing runtime.** If you already started a T4 session named
  `training`, enter `training` to run this buffer's cells there.
- **Share Python state across files.** Set two buffers to the same session name
  to share variables, imports, and installed packages.
- **Keep using a runtime after renaming a file.** Check the session name before
  renaming, then enter that name from the renamed file's buffer.

If the prompt is prefilled with a session name, delete it and press Enter with
the input empty. If the prompt is already empty, just press Enter. This removes
the override for the current buffer and restores the file-specific session name.

### Google Drive

Run `M-x google-colab-drivemount` and follow the authorization prompts in the Emacs terminal. The runtime mounts Drive at `/content/drive`.
You can queue cells in the same session while Drive is mounting. They run in
submission order after the mount succeeds. A failed or cancelled mount clears
the waiting cells.

![Mounting Google Drive from the Emacs terminal](demo/drivemount.png)

### Google Cloud authentication

Use `google-colab-auth` to sign in to Google Cloud from the Colab runtime
attached to your Python buffer. This lets cells use services such as BigQuery
and Cloud Storage.

1. Start the Colab session, then run `M-x google-colab-auth` from the Python buffer.
2. Complete Google sign-in in the browser tab that opens and copy the authorization code.
3. Return to Emacs, paste the code at the masked `Google Cloud authorization code`
   prompt, and press Enter.

![Emacs minibuffer waiting for the Google Cloud authorization code](demo/auth.png)

Emacs reports the outcome in the echo area and the mode-line tooltip. You can
queue cells in the same session while Colab confirms sign-in. They run in
submission order after sign-in succeeds. A failed or cancelled sign-in clears
the waiting cells. Press `C-g` at the authorization code prompt to cancel.

## License

See the [GNU General Public License, version 3](LICENSE).
