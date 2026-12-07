# editor-in-chief

On macOS, ordinary Markdown opens in cmux when available. For other requests,
open files in Xcode when they belong to an open Xcode project, then
in VS Code when the project is already open there, and otherwise in Fresh.
Xcode detection recognizes CMake `build` and JUCE `Builds/MacOSX` layouts.
For VS Code and Fresh, a project's identity is the Git worktree root or, for
files outside Git, the file's containing directory.

When routed to Fresh, the launcher first checks whether a running daemon holds
the file's Fresh 0.5.9 lock. It can also reuse a daemon whose workspace path
Fresh lists for the project or requested folder. Named daemons without a
matching file lock or a listed workspace path cannot be identified by folder.

With the cmux CLI on PATH, the launcher focuses its cached tab for the selected
daemon or opens a tab and attaches to it. Without cmux, existing daemons receive
file requests directly, while folder requests attach in the current terminal.
If there is no matching daemon, the launcher starts Fresh in a cmux tab or
in the current terminal. Check the available commands with:

```sh
command -v xed code fresh cmux realpath
```

If `code` is missing, open VS Code's Command Palette and run
**Shell Command: Install 'code' command in PATH**. The `xed` command comes with
Xcode; make sure Xcode is installed and its command-line tools are configured.

### VS Code setup

Set `window.title` in VS Code's user settings to include the project path.
This allows the launcher to identify a live local folder window by its full
path even when two projects have the same name. Open the project root as a
folder in VS Code.

```json
{
  "window.title": "${dirty}${activeEditorShort}${separator}${rootName} [editor-in-chief: ${rootPath}]"
}
```

## Install

From the repository directory, copy the script into your user executable directory:

```sh
mkdir -p "$HOME/.local/bin"
install -m 755 editor-in-chief.sh "$HOME/.local/bin/editor-in-chief"
```

Add these lines to `~/.zshrc` (or the startup file for your shell):

```sh
export PATH="$HOME/.local/bin:$PATH"
export EDITOR=editor-in-chief
export VISUAL=editor-in-chief
```

Set both variables because some tools prefer `VISUAL` over `EDITOR`. Open a new
terminal or run `source ~/.zshrc` to apply the settings to your current terminal.
Verify the command is available with `command -v editor-in-chief`.

To update an installed copy, run the `install` command again after updating this
repository. Alternatively, use a symlink so repository changes take effect
immediately (keep the repository at the same location):

```sh
ln -s "$PWD/editor-in-chief.sh" "$HOME/.local/bin/editor-in-chief"
```

Use the symlink instead of copying the script; if you already installed a copy,
remove that copy before creating the symlink.

## Usage

```sh
editor-in-chief path/to/file.cpp:42:5
```

Run `editor-in-chief .` to open the current folder in Fresh, or pass another
directory to open it as a workspace. With cmux, reopening the same folder
focuses its existing tab.

You can open a new file by passing its path. If its parent directory is
missing, the launcher opens the path in Fresh without creating directories.
Fresh uses the Git worktree that contains the nearest existing directory,
or starts in that directory if it is outside Git. When routed to Xcode, the
launcher asks `xed` to create an empty file.

The script accepts `file`, `file:line`, and `file:line:column`, including the
format passed by the Rust `editor-command` crate's `Editor::open_at` method.
It also accepts the vi/emacs-style `+line` or `+line:column` argument before the
file, as passed by tools such as `git-mediate`:

```sh
editor-in-chief +42 path/to/file.cpp
```

It selects the line in Xcode, or the line and column in VS Code and Fresh.
With a GUI editor or cmux, the script returns after opening the file. Pass
`--wait` before the file argument to wait until the file is closed. When Fresh
runs in the current terminal, the script returns when Fresh exits.

```sh
editor-in-chief --wait path/to/file.cpp:42:5
```

Existing `.md` and `.markdown` files open in cmux when the mode is `auto`,
there is no line or column target, `--wait` is absent, and the caller is outside
`git-mediate`. If cmux cannot open the file, the launcher uses its usual editor
routing.

Use `--markdown-mode source` to open a `.md` or `.markdown` file in Fresh's
Source mode when using a daemon, including through cmux. The default
`--markdown-mode auto` requests Source mode when `git-mediate` is a parent
process. Use `--markdown-mode default` to let Fresh choose its normal view
even from `git-mediate`. The override uses Fresh 0.5.10's scripting CLI and
the English **Markdown: Source Mode** palette command. A standalone Fresh
launch uses Fresh's normal view.

For tools that need editing to finish before continuing, such as Git when editing
a commit message, include `--wait` in the editor setting:

```sh
export EDITOR='editor-in-chief --wait'
export VISUAL='editor-in-chief --wait'
```

To keep the default editor setting without waiting and enable waiting only for
Git, use:

```sh
git config --global core.editor 'editor-in-chief --wait'
```

Paths containing spaces and colons are supported. If the entire argument names
an existing file, it is treated literally, even when it ends in `:42` or `:42:5`.
Otherwise, trailing numeric components are interpreted as a position.

## Tests

Run the routing tests with stub editors and cmux:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests -v
```
