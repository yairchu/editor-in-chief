#!/bin/bash

wait_args=()
line=""
column=""
while [[ $# -gt 1 ]]; do
    if [[ "$1" == "--wait" ]]; then
        wait_args=(--wait)
    elif [[ "$1" =~ ^\+([0-9]+)(:([0-9]+))?$ ]]; then
        # Position in the vi/emacs style: +line or +line:column
        line="${BASH_REMATCH[1]}"
        column="${BASH_REMATCH[3]}"
    else
        break
    fi
    shift
done

if [ "$1" == "" ] || [ "$1" == "--help" ]; then
    echo "Usage: $0 [--wait] [+line[:column]] <file>[:line[:column]]"
    echo "       $0 <directory>"
    echo
    echo "editor-in-chief.sh opens the file in Xcode if it is in an open Xcode project,"
    echo "then in Visual Studio Code if the project is open there, or in Fresh."
    echo "Directory arguments open a Fresh workspace."
    echo "Xcode supports line selection. Visual Studio Code and Fresh support line and column."
    echo "Use --wait to wait until the file is closed before returning."
    exit 1
fi

file="$1"
# Prefer a literal existing filename when its suffix looks like a position.
if [[ -z "$line" && ! -e "$file" ]]; then
    if [[ "$file" =~ ^(.+):([0-9]+):([0-9]+)$ ]]; then
        file="${BASH_REMATCH[1]}"
        line="${BASH_REMATCH[2]}"
        column="${BASH_REMATCH[3]}"
    elif [[ "$file" =~ ^(.+):([0-9]+)$ ]]; then
        file="${BASH_REMATCH[1]}"
        line="${BASH_REMATCH[2]}"
    fi
fi
if [[ -e "$file" || -L "$file" || "$file" == */ ]]; then
    abs_file_path=$(realpath -- "$file") || exit 1
    project_dir=$(dirname -- "$abs_file_path")
else
    # Resolve the existing portion and keep the missing components for Fresh.
    parent_dir=$(dirname -- "$file")
    missing_path="/${file##*/}"
    while [[ ! -e "$parent_dir" && ! -L "$parent_dir" ]]; do
        missing_path="/${parent_dir##*/}$missing_path"
        parent_dir=$(dirname -- "$parent_dir")
    done
    project_dir=$(realpath -- "$parent_dir") || exit 1
    if [[ ! -d "$project_dir" ]]; then
        printf 'Not a directory: %s\n' "$project_dir" >&2
        exit 1
    fi
    abs_file_path="${project_dir%/}$missing_path"
fi
if [[ -d "$abs_file_path" ]]; then
    directory_arg=true
    project_dir="$abs_file_path"
else
    directory_arg=false
    file_dir=$(dirname -- "$abs_file_path")
    git_root=$(git -C "$project_dir" rev-parse --show-toplevel 2>/dev/null) &&
        project_dir=$(realpath "$git_root")
fi

open_xcode_projects=""
# Querying Xcode through AppleScript can launch it, so check its process first.
if ! $directory_arg && [[ -d "$file_dir" ]] && pgrep -x Xcode >/dev/null; then
    open_xcode_projects=$( osascript -e '
tell application "Xcode"
    set res to {}
    repeat with w in windows
        try
            set end of res to path of document of w
        end try
    end repeat
    set text item delimiters of AppleScript to linefeed
    return res as text
end tell
')
fi

while IFS= read -r proj_file; do
    [[ -n "$proj_file" ]] || continue
    proj_dir=$(dirname "$proj_file")
    if [[ $(basename "$proj_dir") == "build" ]]; then
        # Probably a cmake build directory
        proj_dir=$(dirname "$proj_dir")
    elif [[ $(basename "$proj_dir") == "MacOSX" ]]; then
        # Looks like a JUCE projucer generated project
        parent_dir=$(dirname "$proj_dir")
        if [[ $(basename "$parent_dir") == "Builds" ]]; then
            # Yep, it's a JUCE projucer project
            proj_dir=$(dirname "$parent_dir")
        fi
    fi
    proj_dir=$(cd "$proj_dir" && pwd -P) || continue

    if [[ "$abs_file_path" == "$proj_dir/"* ]]; then
        xed_args=("${wait_args[@]}")
        if [[ -n "$line" ]]; then
            xed_args+=(--line "$line")
        fi
        if [[ ! -e "$abs_file_path" ]]; then
            exec xed "${xed_args[@]}" --create "$abs_file_path" </dev/null
        fi
        exec xed "${xed_args[@]}" "$abs_file_path"
    fi
done <<< "$open_xcode_projects"

position="$abs_file_path"
if ! $directory_arg && [[ -n "$line" ]]; then
    position="$position:$line"
    [[ -z "$column" ]] || position="$position:$column"
fi

if ! $directory_arg && [[ -d "$file_dir" ]] && command -v code >/dev/null && pgrep -f '/Visual Studio Code\.app/Contents/MacOS/' >/dev/null; then
    # The configured title exposes a full path in the live local workspace
    # section of --status. Folder basenames alone cannot identify a project.
    while IFS= read -r status_line; do
        if [[ "$status_line" == "|  Window ("*" [editor-in-chief: $project_dir])" ]]; then
            if [[ -n "$line" ]]; then
                exec code --reuse-window "${wait_args[@]}" --goto "$position"
            fi
            exec code --reuse-window "${wait_args[@]}" "$abs_file_path"
        fi
    done < <(code --status 2>/dev/null)
fi

cd "$project_dir" || exit 1
if ! command -v cmux >/dev/null; then
    exec fresh "${wait_args[@]}" "$position"
fi
fresh_bin=$(command -v fresh) || { echo "Fresh is required on PATH" >&2; exit 1; }

# Use one named daemon per canonical project directory, including worktrees.
digest=$(printf '%s' "$project_dir" | shasum -a 256) || exit 1
session="eci-${digest:0:20}"
state_dir="$HOME/Library/Caches/editor-in-chief"
(umask 077; mkdir -p "$state_dir") || exit 1
tab_file="$state_dir/$session"
lock_file="$tab_file.lock"

# Serialize tab creation, then release the lock before any --wait request.
deadline=$((SECONDS + 15))
until shlock -p "$$" -f "$lock_file"; do
    if (( SECONDS >= deadline )); then
        echo "Timed out waiting for another Fresh launch in $project_dir" >&2
        exit 1
    fi
    sleep 0.1
done
trap 'rm -f "$lock_file"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

daemon_running() {
    fresh --cmd daemon list | grep -Fxq "  $session"
}

if ! { read -r workspace surface < "$tab_file" &&
    daemon_running &&
    cmux focus-panel --workspace "$workspace" --panel "$surface" >/dev/null 2>&1; } 2>/dev/null; then
    # cmux runs the initial command through a shell. Quote each path as a
    # literal shell word, including any single quotes.
    shell_quote() {
        local escaped="'\\''"
        printf "'%s'" "${1//\'/$escaped}"
    }
    launch="cd $(shell_quote "$project_dir") && exec $(shell_quote "$fresh_bin") -a $session"
    tab=$(cmux --json --id-format uuids new-surface --focus true --command "$launch") || exit 1
    workspace=$(printf '%s' "$tab" | plutil -extract workspace_id raw -o - -) || exit 1
    surface=$(printf '%s' "$tab" | plutil -extract surface_id raw -o - -) || exit 1
    printf '%s %s\n' "$workspace" "$surface" > "$tab_file" || exit 1

    deadline=$((SECONDS + 15))
    until daemon_running; do
        if (( SECONDS >= deadline )); then
            echo "Fresh did not start in the new cmux tab for $project_dir" >&2
            exit 1
        fi
        sleep 0.1
    done
fi

rm -f "$lock_file" || exit 1
trap - EXIT INT TERM
if $directory_arg; then
    # The workspace is already open in the focused tab.
    exit 0
fi
exec fresh --cmd daemon open-file "$session" "$position" "${wait_args[@]}"
