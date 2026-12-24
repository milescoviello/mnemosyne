# Sourced by bash and zsh. zsh has no `mapfile`, does not expand $'\x1f' in the
# replacement half of ${var//a/b}, and its `echo` turns a `\n` in a title into a
# line break, so none of those appear here.

__mn_perms() {
    local mode="$1"; shift
    local no_bypass="$1"; shift
    [ "$no_bypass" = "1" ] && return 0
    for a in "$@"; do
        case "$a" in
            --dangerously-skip-permissions|--permission-mode|--permission-mode=*) return 0 ;;
        esac
    done
    case "$mode" in
        bypassPermissions) printf '%s\n' --dangerously-skip-permissions ;;
        # "default" is absent: it is not a valid value for --permission-mode.
        plan|acceptEdits|auto|manual|dontAsk) printf '%s\n%s\n' --permission-mode "$mode" ;;
        default) return 0 ;;
        # Transcripts from before the field existed resume without prompts.
        "") printf '%s\n' --dangerously-skip-permissions ;;
        # An unknown mode, from a newer Claude Code, resumes with prompts on.
        *) return 0 ;;
    esac
}

# A new window's login shell, or a tmux server started elsewhere, can have a
# different PATH.
__mn_claude() {
    local c; c="$(command -v claude 2>/dev/null)"
    case "$c" in /*) printf '%s\n' "$c" ;; *) printf '%s\n' claude ;; esac
}

__mn_quote() {
    local w out=""
    for w in "$@"; do out+="$(printf '%q' "$w") "; done
    printf '%s' "${out% }"
}

# Terminals people install themselves come first: Debian's GNOME and XFCE ship
# xterm next to their own.
__mn_term_open() {
    local cwd="$1" inner="$2" term
    local -a cmd
    for term in $MN_TERMINAL alacritty konsole kitty wezterm foot ghostty \
            ptyxis gnome-terminal kgx xfce4-terminal mate-terminal qterminal \
            tilix terminator lxterminal urxvt cosmic-term \
            xdg-terminal-exec x-terminal-emulator xterm; do
        command -v "$term" >/dev/null 2>&1 || continue
        case "$term" in
            alacritty) cmd=("$term" --working-directory "$cwd" -e bash -lc "$inner") ;;
            konsole)   cmd=("$term" --workdir "$cwd" -e bash -lc "$inner") ;;
            kitty)     cmd=("$term" --directory "$cwd" bash -lc "$inner") ;;
            wezterm)   cmd=("$term" start --cwd "$cwd" -- bash -lc "$inner") ;;
            foot)      cmd=("$term" --working-directory="$cwd" bash -lc "$inner") ;;
            ghostty)   cmd=("$term" --working-directory="$cwd" -e bash -lc "$inner") ;;
            ptyxis)    cmd=("$term" --new-window --working-directory="$cwd" -- bash -lc "$inner") ;;
            gnome-terminal|kgx) cmd=("$term" --working-directory="$cwd" -- bash -lc "$inner") ;;
            # their -e takes one word and reads `-lc` as an option
            xfce4-terminal|mate-terminal|terminator) cmd=("$term" --working-directory="$cwd" -x bash -lc "$inner") ;;
            tilix)     cmd=("$term" -w "$cwd" -x bash -lc "$inner") ;;
            qterminal) cmd=("$term" --workdir "$cwd" -e bash -lc "$inner") ;;
            lxterminal) cmd=("$term" --working-directory="$cwd" -e bash -lc "$inner") ;;
            urxvt)     cmd=("$term" -cd "$cwd" -e bash -lc "$inner") ;;
            xdg-terminal-exec) cmd=("$term" bash -lc "$inner") ;;
            *)         cmd=("$term" -e bash -lc "$inner") ;;
        esac
        __mn_spawn "${cmd[@]}"
        printf '%s\n' "$term"
        return 0
    done

    # macOS: Terminal.app is given a script, which keeps the command out of
    # AppleScript quoting.
    if command -v osascript >/dev/null 2>&1; then
        local tmp; tmp="$(mktemp -t mn-open)" || return 1
        printf '#!/bin/sh\nrm -f %q\ncd %q\n%s\n' "$tmp" "$cwd" "$inner" > "$tmp"
        chmod +x "$tmp"
        osascript -e "tell application \"Terminal\" to do script \"$tmp\"" \
                  -e 'tell application "Terminal" to activate' >/dev/null
        printf '%s\n' Terminal.app
        return 0
    fi
    return 1
}

# `disown` leaves the child in this process group and session, so closing the
# window running `mn` would send it SIGHUP. `setsid -f` always forks; plain setsid
# refuses in a group leader. BusyBox's setsid has no `-f` and forks when it must.
__mn_spawn() {
    if command -v setsid >/dev/null 2>&1; then
        setsid -f "$@" >/dev/null 2>&1 || { setsid "$@" >/dev/null 2>&1 & disown 2>/dev/null; }
    else
        "$@" >/dev/null 2>&1 &
        disown 2>/dev/null
    fi
}

__mn_tmux_ensure() {
    local cwd="$1" sid="$2" mdl="$3" ttl="$4" want="$5"; shift 5
    [ "$1" = "--" ] && shift
    command -v tmux >/dev/null 2>&1 || { echo "  ✗ tmux is not installed" >&2; return 1; }

    local name="mn-${sid:0:8}"
    [ -n "$want" ] && name="$want"

    # Found by session id in the pane's command, since names are chosen by hand: a
    # chat never gets a second client. A fork is a chat of its own.
    # -u: tmux 3.6 prints a tab as `_` to a client without a UTF-8 locale.
    local have
    have="$(tmux -u list-panes -a -F '#{session_name}	#{pane_start_command}' 2>/dev/null \
            | grep -E -- "[[:space:]\"'](--resume|-r|--session-id)[\"']?[ =][\"']?$sid" \
            | grep -vF -- '--fork-session' | head -1 | cut -f1)"
    if [ -n "$have" ]; then
        printf '%s\nrunning\n' "$have"
        return 0
    fi
    # Several chats opened under one chosen name each need a session of their own.
    if tmux has-session -t "=$name" 2>/dev/null; then
        local n=2
        while tmux has-session -t "=$name-$n" 2>/dev/null; do n=$((n + 1)); done
        name="$name-$n"
    fi
    [ -d "$cwd" ] || { printf '  ✗ folder gone, skipping: %s\n' "$cwd" >&2; return 1; }

    local margs=(); [ -n "$mdl" ] && margs=(--model "$mdl")
    local wname; wname="$(printf '%s' "$ttl" | tr -c 'a-zA-Z0-9._-' '-')"; wname="${wname:0:18}"
    [ -z "$wname" ] && wname="$name"
    # Separate words: tmux gives a single string to the default shell to parse.
    if tmux new-session -d -s "$name" -n "$wname" -c "$cwd" \
           "$(__mn_claude)" --resume "$sid" "${margs[@]}" "$@" 2>/dev/null; then
        printf '%s\nnew\n' "$name"
        return 0
    fi
    printf '  ✗ could not create tmux session %s\n' "$name" >&2
    return 1
}

__mn_opened() {
    if [ "$3" = running ]; then
        printf '  ▶ %s  (%s, already running)\n' "$1" "$2"
    else
        printf '  ▶ %s  (%s)\n' "$1" "$2"
    fi
}

# attach-session fails inside tmux.
__mn_tmux_attach() {
    if [ -n "$TMUX" ]; then tmux switch-client -t "=$1"; else tmux attach-session -t "=$1"; fi
}

# bash collapses a run of tabs in IFS, so an empty field would shift every later
# one. Unit separator is not IFS whitespace and cannot appear in a path or title.
__mn_split() {
    local tab=$'\t' us=$'\x1f'
    local line="${1//$tab/$us}"
    IFS=$us read -r "${@:2}" <<< "$line"
}

mn() {
    # An interactive zsh runs the process substitution in its own process group, and
    # the browser is stopped as it sets up the terminal.
    [ -n "${ZSH_VERSION:-}" ] && setopt local_options no_monitor
    local mine=() fwd=() no_bypass=0 a take_value=0 report=0
    for a in "$@"; do
        if [ "$take_value" = 1 ]; then mine+=("$a"); take_value=0; continue; fi
        # `--restore` may stand alone, so an option after it is not its count.
        if [ "$take_value" = count ]; then
            take_value=0
            case "$a" in -*) ;; *) mine+=("$a"); continue ;; esac
        fi
        # A test in src/main.rs reads the `flags:` tags and holds them to the binary's
        # own list.
        case "$a" in
            -h|--help|-V|--version|--list|--json|--refresh|--stats|--update|--check-update|--write-config) mine+=("$a"); report=1 ;;  # flags: report
            --search) mine+=("$a"); report=1; take_value=1 ;;  # flags: report value
            --reopen|--subagents|--no-splash|--no-mouse|--no-model|--no-update) mine+=("$a") ;;  # flags: plan
            --search-mode) mine+=("$a"); take_value=1 ;;  # flags: plan value
            --restore) mine+=("$a"); take_value=count ;;  # flags: plan value
            --ask|--no-bypass) no_bypass=1 ;;
            *) fwd+=("$a") ;;
        esac
    done

    if [ "$report" = 1 ]; then
        command mnemosyne "${mine[@]}" "${fwd[@]}"
        return
    fi

    # mnemosyne prints a window's plan line while the browser is still open, so each
    # is acted on as it arrives. The loop reads a process substitution, not a pipe: in
    # a subshell the `cd` below would be lost. Notes are held back because the browser
    # is still drawing on this terminal.
    local finally="" tmux_first="" notes="" line mode cwd sid mdl prm ttl tmx term inner name state res flag
    local errf; errf="$(mktemp)" || return 1
    # A process substitution hands back no exit status; this is written before the
    # pipe closes, so it is there when the loop ends.
    local stf; stf="$(mktemp)" || { rm -f "$errf"; return 1; }
    # fd 3 and /dev/null: tmux reads stdin and would swallow the next plan line, or
    # keystrokes meant for the browser.
    while IFS= read -r line <&3; do
        [ -z "$line" ] && continue
        __mn_split "$line" mode cwd sid mdl prm ttl tmx
        local extra=(); while IFS= read -r flag; do extra+=("$flag"); done < <(__mn_perms "$prm" "$no_bypass" "${fwd[@]}")
        local margs=(); [ -n "$mdl" ] && margs=(--model "$mdl")

        { case "$mode" in
            here)
                finally="$line"
                ;;
            tmux)
                res="$(__mn_tmux_ensure "$cwd" "$sid" "$mdl" "$ttl" "$tmx" -- "${extra[@]}" "${fwd[@]}" 2>>"$errf")" || continue
                { IFS= read -r name; IFS= read -r state; } <<< "$res"
                [ -z "$tmux_first" ] && tmux_first="$name"
                notes+="$(__mn_opened "$ttl" "tmux $name" "$state")"$'\n'
                ;;
            wintmux)
                [ -d "$cwd" ] || { notes+="  ✗ folder gone, skipping: $cwd"$'\n'; continue; }
                if command -v tmux >/dev/null 2>&1; then
                    res="$(__mn_tmux_ensure "$cwd" "$sid" "$mdl" "$ttl" "$tmx" -- "${extra[@]}" "${fwd[@]}" 2>>"$errf")" || continue
                    { IFS= read -r name; IFS= read -r state; } <<< "$res"
                    # tmux allows spaces and `$(...)` in a name. The `=` stays outside the quotes:
                    # zsh writes a leading one as `\=`.
                    if term="$(__mn_term_open "$cwd" "exec tmux attach-session -t =$(printf %q "$name")")"; then
                        notes+="$(__mn_opened "$ttl" "$term → tmux $name" "$state")"$'\n'
                    else
                        notes+="$(__mn_opened "$ttl" "tmux $name" "$state") — no terminal to show it in; ctrl+t attaches"$'\n'
                    fi
                else
                    inner="cd $(printf %q "$cwd"); exec $(__mn_quote "$(__mn_claude)" --resume "$sid" "${margs[@]}" "${extra[@]}" "${fwd[@]}")"
                    if term="$(__mn_term_open "$cwd" "$inner")"; then
                        notes+="  ▶ $ttl  ($term)"$'\n'
                    else
                        notes+="  ✗ no terminal emulator found (set \$MN_TERMINAL)"$'\n'
                    fi
                fi
                ;;
            window)
                [ -d "$cwd" ] || { notes+="  ✗ folder gone, skipping: $cwd"$'\n'; continue; }
                inner="cd $(printf %q "$cwd"); exec $(__mn_quote "$(__mn_claude)" --resume "$sid" "${margs[@]}" "${extra[@]}" "${fwd[@]}")"
                if term="$(__mn_term_open "$cwd" "$inner")"; then
                    notes+="  ▶ $ttl  ($term)"$'\n'
                else
                    notes+="  ✗ no terminal emulator found (set \$MN_TERMINAL)"$'\n'
                fi
                ;;
            *)
                notes+="$line"$'\n'
                ;;
        esac; } </dev/null
    done 3< <(mnemosyne "${mine[@]}"; echo "$?" > "$stf")

    local st; st="$(cat "$stf")"; rm -f "$stf"
    notes="$(cat "$errf")"$'\n'"$notes"; rm -f "$errf"
    printf '%s' "$notes" | grep -v '^$'
    if [ -n "$tmux_first" ]; then __mn_tmux_attach "$tmux_first"; return 0; fi
    [ -z "$finally" ] && return "${st:-0}"

    __mn_split "$finally" mode cwd sid mdl prm ttl tmx
    local extra=(); while IFS= read -r flag; do extra+=("$flag"); done < <(__mn_perms "$prm" "$no_bypass" "${fwd[@]}")
    local margs=(); [ -n "$mdl" ] && margs=(--model "$mdl")
    if [ -d "$cwd" ]; then cd "$cwd" || return 1
    else printf 'folder is gone: %s — resuming from %s\n' "$cwd" "$PWD"; fi
    printf '▶ %s\n' "$ttl"
    claude --resume "$sid" "${margs[@]}" "${extra[@]}" "${fwd[@]}"
}
