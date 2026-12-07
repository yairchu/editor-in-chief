#!/bin/bash

wait_args=()
markdown_mode=auto
line=""
column=""
while [[ $# -gt 1 ]]; do
    if [[ "$1" == "--wait" ]]; then
        wait_args=(--wait)
    elif [[ "$1" == "--markdown-mode" ]]; then
        if (( $# < 3 )); then
            printf '%s\n' '--markdown-mode needs a mode and a file argument.' >&2
            exit 1
        fi
        markdown_mode="$2"
        shift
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
    echo "Usage: $0 [--wait] [--markdown-mode auto|source|default] [+line[:column]] <file>[:line[:column]]"
    echo "       $0 <directory>"
    echo
    echo "editor-in-chief.sh opens the file in Xcode if it is in an open Xcode project,"
    echo "then in Visual Studio Code if the project is open there, or in Fresh."
    echo "Ordinary Markdown opens in cmux when available."
    echo "Directory arguments open a Fresh workspace."
    echo "Xcode supports line selection. Visual Studio Code and Fresh support line and column."
    echo "Use --wait to wait until the file is closed before returning."
    exit 1
fi

case "$markdown_mode" in
    auto|source|default) ;;
    *) printf 'Invalid Markdown mode: %s\n' "$markdown_mode" >&2; exit 1 ;;
esac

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

called_by_git_mediate() {
    local ancestor="$PPID" parent executable
    while [[ "$ancestor" =~ ^[0-9]+$ ]] && (( ancestor > 1 )); do
        read -r parent executable < <(ps -p "$ancestor" -o ppid= -o comm= 2>/dev/null) || return 1
        [[ "${executable##*/}" == git-mediate ]] && return 0
        ancestor="$parent"
    done
    return 1
}

markdown_source=false
if ! $directory_arg && [[ "$abs_file_path" == *.md || "$abs_file_path" == *.markdown ]]; then
    if [[ "$markdown_mode" == source ]] ||
        { [[ "$markdown_mode" == auto ]] && called_by_git_mediate; }; then
        markdown_source=true
    elif [[ "$markdown_mode" == auto && -z "$line" && -f "$abs_file_path" ]] &&
        (( ${#wait_args[@]} == 0 )) && command -v cmux >/dev/null &&
        cmux open --focus true "$abs_file_path" >/dev/null 2>&1; then
        exit 0
    fi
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
fresh_bin=$(command -v fresh) || { echo "Fresh is required on PATH" >&2; exit 1; }

switch_markdown_to_source() {
    local path_json result deadline=$((SECONDS + 3))
    path_json=$(/usr/bin/perl -MJSON::PP -MEncode -e '
        print JSON::PP->new->ascii->allow_nonref->encode(decode("UTF-8", $ARGV[0]))
    ' "$abs_file_path") || return 1
    while (( SECONDS < deadline )); do
        result=$("$fresh_bin" --cmd script run --session "$session" - 2>/dev/null <<EOF
if (editor.getBufferPath(editor.getActiveBufferId()) !== $path_json) return false;
return await editor.runCommand("Markdown: Source Mode");
EOF
        ) && [[ "$result" == true ]] && return 0
        sleep 0.1
    done
    printf 'Fresh could not switch %s to Markdown Source mode.\n' "$abs_file_path" >&2
}

open_fresh_file() {
    if ! $markdown_source; then
        exec "$fresh_bin" --cmd daemon open-file "$session" "$position" "${wait_args[@]}"
    fi
    if (( ${#wait_args[@]} )); then
        # The open request returns when the file closes, so check focus alongside it.
        switch_markdown_to_source &
        exec "$fresh_bin" --cmd daemon open-file "$session" "$position" "${wait_args[@]}"
    fi
    "$fresh_bin" --cmd daemon open-file "$session" "$position" || return $?
    switch_markdown_to_source
}

# Use one named daemon per canonical project directory when Fresh has no match.
digest=$(printf '%s' "$project_dir" | shasum -a 256) || exit 1
session="eci-${digest:0:20}"
# Fresh lists directory daemons as "PATH  (name: ID)" and named daemons as "ID".
fresh_daemons() {
    local row id workspace name_pattern='^(/.*)  \(name: ([^()]+)\)$'
    while IFS= read -r row; do
        [[ "$row" == "  "* ]] || continue
        row="${row#  }"
        id="$row"
        workspace=""
        if [[ "$row" =~ $name_pattern ]]; then
            id="${BASH_REMATCH[2]}"
            workspace="${BASH_REMATCH[1]}"
        fi
        [[ -z "$id" || "$id" == -* || "$id" == */* || "$id" == *$'\t'* ]] && continue
        printf '%s\t%s\n' "$id" "$workspace"
    done < <("$fresh_bin" --cmd daemon list 2>/dev/null)
}

fresh_file_owner() {
    local recovery_dir digest
    recovery_dir=$("$fresh_bin" --cmd config paths 2>/dev/null |
        sed -n 's/^  recovery\/:    //p')
    [[ -n "$recovery_dir" ]] || return 1
    digest=$(printf '%s' "$abs_file_path" | shasum -a 256) || return 1

    # Fresh 0.5.9 stores the PID and canonical path under a held flock.
    # An unlocked file can be left behind after a crash.
    /usr/bin/perl -MFcntl=:flock -MErrno=EWOULDBLOCK -e '
        open my $lock, "<", $ARGV[0] or exit 1;
        exit 1 if flock($lock, LOCK_SH | LOCK_NB) || $! != EWOULDBLOCK;
        chomp(my $pid = <$lock> // "");
        local $/;
        my $path = <$lock> // "";
        print "$pid\n" if $pid =~ /\A[1-9][0-9]*\z/ && $path eq $ARGV[1];
    ' "$recovery_dir/open/${digest:0:16}.lock" "$abs_file_path"
}

discover_fresh_daemon() {
    local candidate workspace owner="" pid folder_match="" socket_dir
    local managed_match=""
    IFS=$'\t' read -r candidate workspace || return 1
    socket_dir="${XDG_RUNTIME_DIR:+$XDG_RUNTIME_DIR/fresh}"
    socket_dir="${socket_dir:-/tmp/fresh-$UID}"
    if ! $directory_arg && [[ -f "$abs_file_path" ]]; then
        owner=$(fresh_file_owner)
    fi

    while :; do
        if [[ -n "$owner" ]] && pid=$(cat "$socket_dir/$candidate.pid" 2>/dev/null) &&
            [[ "$pid" == "$owner" ]]; then
            printf '%s\n' "$candidate"
            return
        fi
        if [[ "$workspace" == "$project_dir" ]]; then
            folder_match="$candidate"
        elif [[ "$candidate" == "$session" ]]; then
            managed_match="$candidate"
        fi
        IFS=$'\t' read -r candidate workspace || break
    done
    local match="${folder_match:-$managed_match}"
    [[ -n "$match" ]] && printf '%s\n' "$match"
}

existing_session=$(discover_fresh_daemon < <(fresh_daemons))
session="${existing_session:-$session}"
if ! command -v cmux >/dev/null; then
    if [[ -z "$existing_session" ]]; then
        if $markdown_source; then
            printf 'Markdown Source mode requires a Fresh daemon. Opening %s with Fresh defaults.\n' "$abs_file_path" >&2
        fi
        exec "$fresh_bin" "${wait_args[@]}" "$position"
    fi
    if $directory_arg; then
        exec "$fresh_bin" -a "$session"
    fi
    open_fresh_file
    exit $?
fi

state_dir="$HOME/Library/Caches/editor-in-chief"
(umask 077; mkdir -p "$state_dir") || exit 1
if [[ "$session" =~ ^eci-[0-9a-f]{20}$ ]]; then
    tab_file="$state_dir/$session"
else
    digest=$(printf '%s' "$session" | shasum -a 256) || exit 1
    tab_file="$state_dir/daemon-${digest:0:20}"
fi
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
    fresh_daemons | cut -f 1 | grep -Fxq -- "$session"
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
    launch="cd $(shell_quote "$project_dir") && exec $(shell_quote "$fresh_bin") -a $(shell_quote "$session")"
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
open_fresh_file
