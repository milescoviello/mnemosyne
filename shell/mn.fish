function mn --description 'Browse, search, tag and resume Claude Code sessions (mnemosyne)'
    # A function, because a child process cannot change this shell's folder.

    set -l mine
    set -l fwd
    set -l no_bypass 0
    set -l take_value 0
    set -l report 0
    for a in $argv
        if test "$take_value" = 1
            set -a mine $a
            set take_value 0
            continue
        end
        # `--restore` may stand alone, so an option after it is not its count.
        if test "$take_value" = count
            set take_value 0
            if not string match -q -- '-*' $a
                set -a mine $a
                continue
            end
        end
        # A test in src/main.rs reads the `flags:` tags and holds them to the binary's
        # own list.
        switch $a
            case -h --help -V --version --list --json --refresh --stats --update --check-update --write-config  # flags: report
                set -a mine $a
                set report 1
            case --search  # flags: report value
                set -a mine $a
                set report 1
                set take_value 1
            case --reopen --subagents --no-splash --no-mouse --no-model --no-update  # flags: plan
                set -a mine $a
            case --search-mode  # flags: plan value
                set -a mine $a
                set take_value 1
            case --restore  # flags: plan value
                set -a mine $a
                set take_value count
            case --ask --no-bypass
                set no_bypass 1
            case '*'
                set -a fwd $a
        end
    end

    if test $report -eq 1
        command mnemosyne $mine $fwd
        return
    end

    # mnemosyne prints a window's plan line while the browser is still open, so each
    # is acted on as it arrives.
    set -l finally ""
    set -l tmux_first ""
    # The browser is still drawing on this terminal while these run.
    set -l notes
    mnemosyne $mine | while read -l line
        test -z "$line"; and continue
        set -l p (string split \t -- $line)
        # /dev/null: tmux reads stdin and would swallow the next plan line, or
        # keystrokes meant for the browser.
        begin
            set -l extra (__mn_perms "$p[5]" $no_bypass $fwd)
            switch $p[1]
                case here
                    set finally $line
                case tmux
                    set -l res (__mn_tmux_ensure "$p[2]" "$p[3]" "$p[4]" "$p[6]" "$p[7]" -- $extra $fwd 2>&1)
                    if test $status -eq 0
                        test -z "$tmux_first"; and set tmux_first $res[-2]
                        set -a notes (__mn_opened "$p[6]" "tmux $res[-2]" $res[-1])
                    else
                        set -a notes $res
                    end
                case wintmux
                    set -a notes (__mn_wintmux "$p[2]" "$p[3]" "$p[4]" "$p[6]" "$p[7]" -- $extra $fwd 2>&1)
                case window
                    set -a notes (__mn_window "$p[2]" "$p[3]" "$p[4]" "$p[6]" -- $extra $fwd 2>&1)
                case '*'
                    set -a notes $line
            end
        end </dev/null
    end
    set -l st $pipestatus[1]

    for n in $notes
        echo $n
    end
    if test -n "$tmux_first"
        __mn_tmux_attach $tmux_first
        return 0
    end
    test -z "$finally"; and return $st

    set -l p (string split \t -- $finally)
    set -l cwd $p[2]
    set -l sid $p[3]
    set -l mdl $p[4]
    set -l ttl $p[6]
    set -l extra (__mn_perms "$p[5]" $no_bypass $fwd)
    if test -d "$cwd"
        cd "$cwd"; or return 1
    else
        echo "folder is gone: $cwd — resuming from "(pwd)
    end
    set -l margs
    test -n "$mdl"; and set margs --model $mdl
    echo "▶ $ttl"
    claude --resume $sid $margs $extra $fwd
end

function __mn_tmux_ensure --description 'Make sure a tmux session exists for this chat; echo its name'
    set -l cwd $argv[1]
    set -l sid $argv[2]
    set -l mdl $argv[3]
    set -l ttl $argv[4]
    set -l want $argv[5]
    # By position: a title, model or name can itself be `--`.
    set -l extra
    test "$argv[6]" = --; and set extra $argv[7..-1]

    if not command -q tmux
        echo "  ✗ tmux is not installed" >&2
        return 1
    end
    set -l name "mn-"(string sub -l 8 -- $sid)
    test -n "$want"; and set name $want

    # Found by session id in the pane's command, since names are chosen by hand: a
    # chat never gets a second client. A fork is a chat of its own.
    # -u: tmux 3.6 prints a tab as `_` to a client without a UTF-8 locale.
    set -l running (tmux -u list-panes -a -F '#{session_name}	#{pane_start_command}' 2>/dev/null \
        | string match -r '^[^\t]+\t.*[\s\x22\x27](--resume|-r|--session-id)[\x22\x27]?[ =][\x22\x27]?'$sid'.*$' \
        | string match -v -- '*--fork-session*' | head -1)
    if test -n "$running"
        # Builtins only: fish collects an outside command's output on its own time, and
        # `running` could arrive before the name.
        set -l fields (string split \t -- $running)
        echo $fields[1]
        echo running
        return 0
    end
    # Several chats opened under one chosen name each need a session of their own.
    if tmux has-session -t "="$name 2>/dev/null
        set -l n 2
        while tmux has-session -t "="$name-$n 2>/dev/null
            set n (math $n + 1)
        end
        set name $name-$n
    end

    if not test -d "$cwd"
        echo "  ✗ folder gone, skipping: $cwd" >&2
        return 1
    end
    set -l margs
    test -n "$mdl"; and set margs --model $mdl
    set -l wname (string sub -l 18 -- (string replace -ra '[^a-zA-Z0-9._-]' '-' -- $ttl))
    test -z "$wname"; and set wname $name

    # Separate words: tmux gives a single string to the default shell to parse.
    if tmux new-session -d -s $name -n "$wname" -c "$cwd" (__mn_claude) --resume $sid $margs $extra 2>/dev/null
        echo $name
        echo new
        return 0
    end
    echo "  ✗ could not create tmux session $name" >&2
    return 1
end

function __mn_wintmux --description 'Open a resumed session in its own window, running under tmux'
    if not command -q tmux
        __mn_window $argv[1..4] $argv[6..-1]
        return $status
    end
    # stderr is where the browser is still drawing.
    set -l res (__mn_tmux_ensure $argv 2>&1)
    or begin
        printf '%s\n' $res
        return 1
    end
    set -l name $res[-2]
    set -l state $res[-1]
    set -l ttl $argv[4]
    # tmux allows spaces and `(...)` in a name.
    set -l term (__mn_term_open "$argv[1]" "exec tmux attach-session -t "(string escape -- "=$name"))
    or begin
        echo (__mn_opened "$ttl" "tmux $name" $state)" — no terminal to show it in; ctrl+t attaches"
        return 0
    end
    __mn_opened "$ttl" "$term → tmux $name" $state
end

function __mn_opened --description 'One line saying where a chat went'
    if test "$argv[3]" = running
        echo "  ▶ $argv[1]  ($argv[2], already running)"
    else
        echo "  ▶ $argv[1]  ($argv[2])"
    end
end

function __mn_tmux_attach --description 'Attach to a tmux session, from inside or outside tmux'
    # attach-session fails inside tmux.
    if set -q TMUX
        tmux switch-client -t "="$argv[1]
    else
        tmux attach-session -t "="$argv[1]
    end
end

function __mn_perms --description 'Map a session\'s recorded permission mode to claude flags'
    set -l mode $argv[1]
    set -l no_bypass $argv[2]
    set -l fwd $argv[3..-1]

    if test "$no_bypass" = 1
        return 0
    end
    if contains -- --dangerously-skip-permissions $fwd; or contains -- --permission-mode $fwd
        or string match -q -- '--permission-mode=*' $fwd
        return 0
    end

    switch $mode
        case bypassPermissions
            echo --dangerously-skip-permissions
        case plan acceptEdits auto manual dontAsk
            # "default" is absent: it is not a valid value for --permission-mode.
            echo --permission-mode
            echo $mode
        case default
            return 0
        case ''
            # Transcripts from before the field existed resume without prompts.
            echo --dangerously-skip-permissions
        case '*'
            # An unknown mode, from a newer Claude Code, resumes with prompts on.
            return 0
    end
end

function __mn_window --description 'Open one resumed session in its own terminal window'
    set -l cwd $argv[1]
    set -l sid $argv[2]
    set -l mdl $argv[3]
    set -l ttl $argv[4]
    # By position: the title can itself be `--`.
    set -l extra
    test "$argv[5]" = --; and set extra $argv[6..-1]

    if not test -d "$cwd"
        echo "  ✗ folder gone, skipping: $cwd"
        return 1
    end
    set -l margs
    test -n "$mdl"; and set margs --model $mdl
    set -l inner "cd "(string escape -- $cwd)"; exec "(string join ' ' -- (string escape -- (__mn_claude) --resume $sid $margs $extra))

    set -l term (__mn_term_open "$cwd" "$inner")
    or begin
        echo "  ✗ no terminal emulator found (set \$MN_TERMINAL)"
        return 1
    end
    echo "  ▶ $ttl  ($term)"
end

function __mn_claude --description 'The claude this shell would run, as a path'
    # A new window's login shell, or a tmux server started elsewhere, can have a
    # different PATH.
    command -s claude; or echo claude
end

function __mn_term_open --description 'Run a command in a new terminal window; echo the terminal used'
    set -l cwd $argv[1]
    set -l inner $argv[2]

    # Terminals people install themselves come first: Debian's GNOME and XFCE ship
    # xterm next to their own.
    set -l cmd
    for term in $MN_TERMINAL alacritty konsole kitty wezterm foot ghostty \
            ptyxis gnome-terminal kgx xfce4-terminal mate-terminal qterminal \
            tilix terminator lxterminal urxvt cosmic-term \
            xdg-terminal-exec x-terminal-emulator xterm
        test -z "$term"; and continue
        command -q $term; or continue
        switch $term
            case alacritty
                set cmd $term --working-directory "$cwd" -e fish -lc "$inner"
            case konsole
                set cmd $term --workdir "$cwd" -e fish -lc "$inner"
            case kitty
                set cmd $term --directory "$cwd" fish -lc "$inner"
            case wezterm
                set cmd $term start --cwd "$cwd" -- fish -lc "$inner"
            case foot
                set cmd $term --working-directory="$cwd" fish -lc "$inner"
            case ghostty
                set cmd $term --working-directory="$cwd" -e fish -lc "$inner"
            case ptyxis
                set cmd $term --new-window --working-directory="$cwd" -- fish -lc "$inner"
            case gnome-terminal kgx
                set cmd $term --working-directory="$cwd" -- fish -lc "$inner"
            # their -e takes one word and reads `-lc` as an option
            case xfce4-terminal mate-terminal terminator
                set cmd $term --working-directory="$cwd" -x fish -lc "$inner"
            case tilix
                set cmd $term -w "$cwd" -x fish -lc "$inner"
            case qterminal
                set cmd $term --workdir "$cwd" -e fish -lc "$inner"
            case lxterminal
                set cmd $term --working-directory="$cwd" -e fish -lc "$inner"
            case urxvt
                set cmd $term -cd "$cwd" -e fish -lc "$inner"
            case xdg-terminal-exec
                set cmd $term fish -lc "$inner"
            case '*'
                set cmd $term -e fish -lc "$inner"
        end
        __mn_spawn $cmd
        echo $term
        return 0
    end

    # macOS: Terminal.app is given a script, which keeps the command out of
    # AppleScript quoting.
    if command -q osascript
        set -l tmp (mktemp -t mn-open)
        # /bin/sh reads the script and cannot read fish's `'John\'s'` quoting, so the
        # command goes to fish as one sh word.
        printf '#!/bin/sh\nrm -f %s\ncd %s\nexec fish -lc %s\n' (__mn_sh_quote $tmp) (__mn_sh_quote $cwd) (__mn_sh_quote "$inner") >$tmp
        chmod +x $tmp
        osascript -e "tell application \"Terminal\" to do script \"$tmp\"" \
            -e 'tell application "Terminal" to activate' >/dev/null
        echo Terminal.app
        return 0
    end
    return 1
end

function __mn_sh_quote --description 'One word, quoted for /bin/sh'
    printf "'%s'" (string replace -a "'" "'\\''" -- $argv[1] | string collect)
end

function __mn_spawn --description 'Start a window that outlives the terminal that asked for it'
    # `disown` leaves the child in this process group and session, so closing the
    # window running `mn` would send it SIGHUP. `setsid -f` always forks; plain setsid
    # refuses in a group leader. BusyBox's setsid has no `-f` and forks when it must.
    if command -q setsid
        command setsid -f $argv >/dev/null 2>&1
        or begin
            command setsid $argv >/dev/null 2>&1 &
            disown
        end
    else
        command $argv >/dev/null 2>&1 &
        disown
    end
end
