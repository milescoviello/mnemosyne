#!/usr/bin/env bash
# Stubs stand in for mnemosyne, claude and the terminal, and tmux runs on a private
# socket, so no real session is touched.
set -u

cd "$(dirname "$0")/.." || exit 1
root=$(pwd)
tmp=$(mktemp -d)
bin="$tmp/bin"
log="$tmp/log"
mkdir -p "$bin" "$tmp/work-a" "$tmp/work-b"

fails=0
checks=0
skips=0

cleanup() {
    [ -x "$bin/tmux" ] && "$bin/tmux" kill-server 2>/dev/null
    rm -rf "$tmp"
}
trap cleanup EXIT

ok() {
    checks=$((checks + 1))
    printf '  ok   %s\n' "$1"
}
bad() {
    checks=$((checks + 1))
    fails=$((fails + 1))
    printf '  FAIL %s\n' "$1"
    printf '       %s\n' "$2"
}
skip() {
    skips=$((skips + 1))
    printf '  skip %s (%s)\n' "$1" "$2"
}

has() { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "expected to find: $2" ;; esac; }
hasnt() { case "$3" in *"$2"*) bad "$1" "should not contain: $2" ;; *) ok "$1" ;; esac; }

# Line 2 of the plan has an empty model: bash collapses the two tabs unless the
# wrapper stops it.
plan_file="$tmp/plan"
cat > "$bin/mnemosyne" <<EOF
#!/bin/sh
{ printf 'mnemosyne:'; printf ' [%s]' "\$@"; echo; } >> "\$MN_TEST_LOG.mn"
cat "$plan_file"
# The browser stays open a moment after handing the plan over; anything the
# wrapper prints before this line would be drawn over it.
if [ -n "\${MN_STUB_LINGER:-}" ]; then
    sleep 1
    echo "-- browser closed --" >&2
fi
# From a process group that is not the terminal's, this stops the process, as the
# browser's setup would.
if [ -n "\${MN_STUB_TTY:-}" ]; then
    stty -echo < /dev/tty && stty echo < /dev/tty
fi
exit \${MN_STUB_EXIT:-0}
EOF

cat > "$bin/claude" <<'EOF'
#!/bin/sh
echo "claude: $*" >> "$MN_TEST_LOG"
{ printf 'claude-args:'; printf ' [%s]' "$@"; echo; } >> "$MN_TEST_LOG"
echo "claude-pwd: $(pwd)" >> "$MN_TEST_LOG"
# The tmux session lives as long as its command.
[ -n "$TMUX" ] && sleep 20
exit 0
EOF

cat > "$bin/faketerm" <<'EOF'
#!/bin/sh
echo "term: $*" >> "$MN_TEST_LOG"
echo "term-sid: $(ps -o sid= -p $$ | tr -d ' ')" >> "$MN_TEST_LOG"
# Not a login shell: /etc/profile can reset PATH and bring back the real claude.
[ "${MN_TERM_RUN:-}" = 1 ] || exit 0
while [ $# -gt 0 ] && [ "$1" != -e ]; do shift; done
[ $# -ge 4 ] || exit 0
sh_=$2; cmd_=$4
case "$sh_" in
    fish) exec fish --no-config -c "$cmd_" ;;
    *) exec "$sh_" -c "$cmd_" ;;
esac
EOF

cat > "$bin/mysid" <<'EOF'
#!/bin/sh
echo "my-sid: $(ps -o sid= -p $PPID | tr -d ' ')"
EOF

real_tmux=$(command -v tmux 2>/dev/null)
if [ -n "$real_tmux" ]; then
    cat > "$bin/tmux" <<EOF
#!/bin/sh
exec "$real_tmux" -L mn-selftest "\$@"
EOF
fi

# kill-server returns before the server has gone, and a dying server closes every
# new connection.
kill_tmux() {
    local pid i=0
    pid=$("$bin/tmux" display-message -p '#{pid}' 2>/dev/null)
    "$bin/tmux" kill-server 2>/dev/null
    [ -n "$pid" ] || return 0
    while kill -0 "$pid" 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
}
chmod +x "$bin"/*

# BusyBox's setsid has no -f and forks when it must.
real_setsid=$(command -v setsid 2>/dev/null)
if [ -n "$real_setsid" ]; then
    mkdir -p "$tmp/busybox"
    cat > "$tmp/busybox/setsid" <<EOF
#!/bin/sh
case "\$1" in -*) echo "setsid: unrecognized option: \${1#-}" >&2; exit 1 ;; esac
exec "$real_setsid" "\$@"
EOF
    chmod +x "$tmp/busybox/setsid"
fi

export PATH="$bin:$PATH"
export MN_TERMINAL=faketerm
# Inside tmux the wrappers use switch-client.
unset TMUX TMUX_PANE
# The installer's conf.d file puts ~/.local/bin, and the real mnemosyne, in front
# of the stubs.
export XDG_CONFIG_HOME="$tmp/config"
export MN_TEST_LOG="$log"

write_plan() { printf '%b' "$1" > "$plan_file"; }

# Windows are detached, and `tmux new-session -d` returns before its command has run.
wait_for() {
    local text="$1" file="$2" wanted_lines="${3:-1}" i=0 found
    while [ $i -lt 50 ]; do
        found=$(grep -cF -- "$text" "$file" 2>/dev/null)
        [ "${found:-0}" -ge "$wanted_lines" ] && return 0
        sleep 0.1
        i=$((i + 1))
    done
    return 1
}

WINTMUX_PLAN="wintmux\t$tmp/work-a\t026bcdb5-8d88-4ad7-9f23-58649bf4f353\tclaude-opus-5\tbypassPermissions\tthe api gateway timeout\n"
WINTMUX_PLAN="${WINTMUX_PLAN}wintmux\t$tmp/work-b\t11111111-2222-3333-4444-555555555555\t\tdefault\tparser byte offsets\n"
WINTMUX_PLAN="${WINTMUX_PLAN}wintmux\t$tmp/no-such-folder\t22222222-3333-4444-5555-666666666666\t\tdefault\tgone\n"

WINDOW_PLAN="window\t$tmp/work-a\t026bcdb5-8d88-4ad7-9f23-58649bf4f353\t\tdefault\tno model recorded\n"

HERE_PLAN="here\t$tmp/work-b\t33333333-4444-5555-6666-777777777777\tclaude-opus-5\tplan\tright here\n"

BYPASS_PLAN="here\t$tmp/work-b\t12121212-3434-5656-7878-909090909090\t\tbypassPermissions\tno prompts\n"

# With no terminal, the attach at the end fails; everything before it runs.
TMUX_PLAN="tmux\t$tmp/work-b\t66666666-7777-8888-9999-000000000000\t\tdefault\tstraight into tmux\t\n"

NAMED_PLAN="wintmux\t$tmp/work-a\t026bcdb5-8d88-4ad7-9f23-58649bf4f353\t\tdefault\tnamed one\tmy-own-name\n"

CLASH_PLAN="wintmux\t$tmp/work-a\t026bcdb5-8d88-4ad7-9f23-58649bf4f353\t\tdefault\tfirst chat\tbatch\n"
CLASH_PLAN="${CLASH_PLAN}wintmux\t$tmp/work-b\t11111111-2222-3333-4444-555555555555\t\tdefault\tsecond chat\tbatch\n"

run_shell() {
    local shell_name="$1" source_line="$2" runner="$3"
    # mn.bash builds a bash command line for the window, also under zsh.
    local inner="${4:-$1}"
    printf '\n%s\n' "$shell_name"

    [ -n "$real_tmux" ] && kill_tmux

    write_plan "$WINTMUX_PLAN"
    : > "$log"
    local out
    out=$("$runner" -c "$source_line; mn" 2>&1)
    wait_for "claude-pwd:" "$log" 2
    wait_for "term-sid:" "$log" 2
    local seen; seen=$(cat "$log")

    has "$shell_name: the title survives field splitting" "parser byte offsets" "$out"
    hasnt "$shell_name: an empty model is not read as the next field" "--model default" "$seen"
    has "$shell_name: a recorded bypass mode comes back" \
        "claude: --resume 026bcdb5-8d88-4ad7-9f23-58649bf4f353 --model claude-opus-5 --dangerously-skip-permissions" "$seen"
    has "$shell_name: a default mode resumes with prompts on" \
        "claude: --resume 11111111-2222-3333-4444-555555555555" "$seen"
    has "$shell_name: a folder that is gone is skipped" "folder gone" "$out"
    hasnt "$shell_name: and nothing is started for it" "22222222" "$seen"

    if [ -n "$real_tmux" ]; then
        has "$shell_name: a window is opened onto the tmux session" \
            "term: -e $inner -lc exec tmux attach-session -t =mn-026bcdb5" "$seen"
        local sessions; sessions=$("$bin/tmux" list-sessions -F '#{session_name}' 2>/dev/null)
        has "$shell_name: the session is named for the chat" "mn-026bcdb5" "$sessions"
        has "$shell_name: and so is the second one" "mn-11111111" "$sessions"

        : > "$log"
        out=$("$runner" -c "$source_line; mn" 2>&1)
        seen=$(cat "$log")
        hasnt "$shell_name: a second run starts no second claude" "claude:" "$seen"
        has "$shell_name: it attaches to what is already there" "already running" "$out"
        kill_tmux
    else
        skip "$shell_name: tmux checks" "tmux is not installed"
    fi

    # tmux allows spaces and `$(...)` in a session name.
    if [ -n "$real_tmux" ]; then
        kill_tmux
        rm -f "$tmp/pwned"
        "$bin/tmux" new-session -d -s 'eft work $(touch pwned)' -c "$tmp/work-a" \
            "claude --resume 026bcdb5-8d88-4ad7-9f23-58649bf4f353"
        write_plan "wintmux\t$tmp/work-a\t026bcdb5-8d88-4ad7-9f23-58649bf4f353\t\tdefault\tquoted one\n"
        : > "$log"
        (cd "$tmp" && MN_TERM_RUN=1 "$runner" -c "$source_line; mn" >/dev/null 2>&1)
        local waited=0
        while [ ! -e "$tmp/pwned" ] && [ "$waited" -lt 30 ]; do
            sleep 0.1; waited=$((waited + 1))
        done
        if [ -e "$tmp/pwned" ]; then
            bad "$shell_name: a tmux name is never run as a command" "touch ran"
        else
            ok "$shell_name: a tmux name is never run as a command"
        fi
        has "$shell_name: and the window still goes to it" "attach-session -t" "$(cat "$log")"
        kill_tmux
    else
        skip "$shell_name: a tmux name that needs quoting" "tmux is not installed"
    fi

    local lim="$tmp/lim" c
    rm -rf "$lim"
    mkdir -p "$lim"
    for c in mktemp cat rm tr head cut sh grep sed printf "$runner"; do
        [ -e "$lim/$c" ] || ln -s "$(command -v "$c")" "$lim/$c" 2>/dev/null
    done
    cp "$bin/mnemosyne" "$bin/claude" "$lim/"
    write_plan "$WINTMUX_PLAN"
    out=$(PATH="$lim" MN_TERMINAL= "$runner" -c "$source_line; mn --restore" 2>&1)
    has "$shell_name: with no tmux and no terminal, it says so" "no terminal emulator found" "$out"

    local lim2="$tmp/lim2" t
    rm -rf "$lim2"
    cp -R "$lim" "$lim2"
    for t in mate-terminal xterm; do
        printf '#!/bin/sh\necho "%s: $*" >> "$MN_TEST_LOG"\n' "$t" > "$lim2/$t"
        chmod +x "$lim2/$t"
    done
    write_plan "$WINDOW_PLAN"
    : > "$log"
    PATH="$lim2" MN_TERMINAL= "$runner" -c "$source_line; mn" >/dev/null 2>&1
    wait_for "terminal: " "$log"
    has "$shell_name: a desktop's own terminal comes before xterm" "mate-terminal: " "$(cat "$log")"

    # MATE's and XFCE's terminals read `-lc` after `-e` as an option of their own.
    local spec want
    rm -rf "$tmp/terms"
    mkdir -p "$tmp/terms"
    for spec in \
        "ptyxis|--new-window --working-directory=$tmp/work-a -- $inner -lc cd" \
        "gnome-terminal|--working-directory=$tmp/work-a -- $inner -lc cd" \
        "kgx|--working-directory=$tmp/work-a -- $inner -lc cd" \
        "xfce4-terminal|--working-directory=$tmp/work-a -x $inner -lc cd" \
        "mate-terminal|--working-directory=$tmp/work-a -x $inner -lc cd" \
        "terminator|--working-directory=$tmp/work-a -x $inner -lc cd" \
        "tilix|-w $tmp/work-a -x $inner -lc cd" \
        "qterminal|--workdir $tmp/work-a -e $inner -lc cd" \
        "lxterminal|--working-directory=$tmp/work-a -e $inner -lc cd" \
        "urxvt|-cd $tmp/work-a -e $inner -lc cd" \
        "cosmic-term|-e $inner -lc cd" \
        "xdg-terminal-exec|$inner -lc cd"; do
        t=${spec%%|*} want=${spec#*|}
        printf '#!/bin/sh\necho "%s: $*" >> "$MN_TEST_LOG"\n' "$t" > "$tmp/terms/$t"
        chmod +x "$tmp/terms/$t"
        write_plan "$WINDOW_PLAN"
        : > "$log"
        PATH="$tmp/terms:$PATH" MN_TERMINAL=$t "$runner" -c "$source_line; mn" >/dev/null 2>&1
        wait_for "$t: " "$log"
        has "$shell_name: $t is told what to run its own way" "$t: $want" "$(cat "$log")"
    done

    mkdir -p "$tmp/locked"
    chmod 000 "$tmp/locked"
    write_plan "here\t$tmp/locked\t026bcdb5-8d88-4ad7-9f23-58649bf4f353\t\tdefault\tlocked\n"
    : > "$log"
    (cd "$tmp" && "$runner" -c "$source_line; mn" >/dev/null 2>&1)
    if [ "$(id -u)" = 0 ]; then
        skip "$shell_name: a folder it cannot enter is not resumed from elsewhere" "root enters anything"
    else
        hasnt "$shell_name: a folder it cannot enter is not resumed from elsewhere" "claude:" "$(cat "$log")"
    fi
    chmod 755 "$tmp/locked"

    if [ -n "$real_tmux" ]; then
        local sid=026bcdb5-8d88-4ad7-9f23-58649bf4f353 form
        for form in "-r $sid" "--resume=$sid" "--session-id $sid"; do
            kill_tmux
            : > "$log"
            "$bin/tmux" new-session -d -s work -c "$tmp/work-a" "claude $form"
            wait_for "claude: $form" "$log"
            write_plan "tmux\t$tmp/work-a\t$sid\t\tdefault\tt\twork\n"
            : > "$log"
            out=$("$runner" -c "$source_line; mn" 2>&1)
            sleep 0.3
            hasnt "$shell_name: one started \`claude ${form%%[ =]*}\` is not started twice" "claude:" "$(cat "$log")"
        done
        kill_tmux
    fi

    if [ -n "$real_tmux" ]; then
        kill_tmux
        write_plan "$WINTMUX_PLAN"
        out=$(MN_STUB_LINGER=1 "$runner" -c "$source_line; mn" 2>&1)
        local early="${out%%"-- browser closed --"*}"
        if [ "$early" = "$out" ]; then
            bad "$shell_name: nothing is printed over the browser" "the stub never said it closed"
        elif [ -n "$early" ]; then
            bad "$shell_name: nothing is printed over the browser" "printed while it was open: $early"
        else
            ok "$shell_name: nothing is printed over the browser"
        fi
        local times; times=$(grep -c "parser byte offsets" <<< "$out")
        if [ "$times" = 1 ]; then
            ok "$shell_name: each window is reported once"
        else
            bad "$shell_name: each window is reported once" "reported $times times"
        fi
        kill_tmux
    else
        skip "$shell_name: nothing printed over the browser" "tmux is not installed"
    fi

    if [ -n "$real_tmux" ]; then
        kill_tmux
        write_plan "$TMUX_PLAN"
        : > "$log"
        out=$("$runner" -c "$source_line; mn" 2>&1)
        local tsess; tsess=$("$bin/tmux" list-sessions -F '#{session_name}' 2>/dev/null)
        has "$shell_name: ctrl+t makes the session" "mn-66666666" "$tsess"
        has "$shell_name: and says so" "straight into tmux  (tmux mn-66666666)" "$out"
        local tn; tn=$(grep -c "straight into tmux" <<< "$out")
        if [ "$tn" = 1 ]; then ok "$shell_name: once"; else bad "$shell_name: once" "said $tn times"; fi
        kill_tmux
    else
        skip "$shell_name: ctrl+t" "tmux is not installed"
    fi

    if [ -n "$real_tmux" ]; then
        kill_tmux
        write_plan "$NAMED_PLAN"
        : > "$log"
        out=$("$runner" -c "$source_line; mn" 2>&1)
        local named; named=$("$bin/tmux" list-sessions -F '#{session_name}' 2>/dev/null)
        has "$shell_name: the session takes the name you gave it" "my-own-name" "$named"
        hasnt "$shell_name: and not the generated one" "mn-026bcdb5" "$named"
        wait_for "claude-pwd:" "$log"

        : > "$log"
        out=$("$runner" -c "$source_line; mn" 2>&1)
        seen=$(cat "$log")
        hasnt "$shell_name: a named session is still found again" "claude:" "$seen"
        has "$shell_name: and attached to by its real name" "tmux my-own-name, already running" "$out"

        # tmux 3.6 prints a tab as `_` to a client without a UTF-8 locale
        out=$(LC_ALL=C "$runner" -c "$source_line; mn" 2>&1)
        has "$shell_name: and without a UTF-8 locale" "tmux my-own-name, already running" "$out"
        kill_tmux
    else
        skip "$shell_name: named tmux session" "tmux is not installed"
    fi

    write_plan "$WINDOW_PLAN"
    : > "$log"
    out=$("$runner" -c "$source_line; mn; mysid" 2>&1)
    wait_for "term-sid: " "$log"
    seen=$(cat "$log")
    local mine theirs
    mine=$(printf '%s' "$out" | sed -n 's/^my-sid: //p' | head -1)
    theirs=$(printf '%s' "$seen" | sed -n 's/^term-sid: //p' | head -1)
    if [ -z "$mine" ] || [ -z "$theirs" ]; then
        skip "$shell_name: window outlives its parent" "could not read session ids"
    elif [ "$mine" = "$theirs" ]; then
        bad "$shell_name: window outlives its parent" \
            "opened in the caller's session ($mine) — closing the terminal would kill it"
    else
        ok "$shell_name: window outlives its parent"
    fi

    if [ -n "$real_setsid" ]; then
        write_plan "$WINDOW_PLAN"
        : > "$log"
        out=$(PATH="$tmp/busybox:$PATH" "$runner" -c "$source_line; mn; mysid" 2>&1)
        wait_for "term-sid:" "$log"
        seen=$(cat "$log")
        has "$shell_name: with BusyBox's setsid, the window still opens" "term: -e" "$seen"
        mine=$(printf '%s' "$out" | sed -n 's/^my-sid: //p' | head -1)
        theirs=$(printf '%s' "$seen" | sed -n 's/^term-sid: //p' | head -1)
        if [ -z "$mine" ] || [ -z "$theirs" ]; then
            # BusyBox's ps has no `-o sid=`
            skip "$shell_name: and outlives its parent" "could not read session ids"
        elif [ "$mine" = "$theirs" ]; then
            bad "$shell_name: and outlives its parent" "opened in the caller's session ($mine)"
        else
            ok "$shell_name: and outlives its parent"
        fi
    else
        skip "$shell_name: BusyBox's setsid" "there is no setsid here"
    fi

    write_plan "$WINDOW_PLAN"
    : > "$log"
    out=$("$runner" -c "$source_line; mn" 2>&1)
    wait_for "term: " "$log"
    seen=$(cat "$log")
    has "$shell_name: a window runs claude directly" "claude --resume 026bcdb5" "$seen"
    hasnt "$shell_name: an empty model adds no flag" "--model" "$seen"

    : > "$log"
    out=$("$runner" -c "$source_line; mn --ask" 2>&1)
    wait_for "term: " "$log"
    seen=$(cat "$log")
    hasnt "$shell_name: --ask refuses to skip permissions" "--dangerously-skip-permissions" "$seen"

    write_plan "$BYPASS_PLAN"
    : > "$log"
    "$runner" -c "$source_line; mn --restore --ask" >/dev/null 2>&1
    seen=$(grep '^claude-args:' "$log")
    has "$shell_name: --restore --ask resumes" "[--resume]" "$seen"
    hasnt "$shell_name: and still refuses to skip permissions" "[--dangerously-skip-permissions]" "$seen"
    : > "$log"
    : > "$log.mn"
    "$runner" -c "$source_line; mn --restore 3 --ask" >/dev/null 2>&1
    has "$shell_name: a count after --restore is still its count" "[--restore] [3]" "$(cat "$log.mn")"
    hasnt "$shell_name: with --ask after it too" "[--dangerously-skip-permissions]" "$(grep '^claude-args:' "$log")"

    if [ -n "$real_tmux" ]; then
        kill_tmux
        write_plan "$CLASH_PLAN"
        : > "$log"
        out=$("$runner" -c "$source_line; mn" 2>&1)
        wait_for "claude-pwd:" "$log" 2
        seen=$(cat "$log")
        local names started
        names=$("$bin/tmux" list-sessions -F '#{session_name}' 2>/dev/null | sort | tr '\n' ' ')
        started=$(grep -c '^claude: --resume' <<< "$seen")
        if [ "$started" = "2" ]; then
            ok "$shell_name: both chats actually started"
        else
            bad "$shell_name: both chats actually started" \
                "started $started; one name for several chats used to collapse them into one"
        fi
        has "$shell_name: the first takes the name" "batch" "$names"
        has "$shell_name: the second gets its own" "batch-2" "$names"
        kill_tmux
    else
        skip "$shell_name: one name several chats" "tmux is not installed"
    fi

    write_plan "$HERE_PLAN"
    : > "$log"
    out=$("$runner" -c "$source_line; mn; pwd" 2>&1)
    seen=$(cat "$log")
    has "$shell_name: resuming here runs claude" \
        "claude: --resume 33333333-4444-5555-6666-777777777777 --model claude-opus-5" "$seen"
    has "$shell_name: and maps the recorded permission mode" "--permission-mode plan" "$seen"
    has "$shell_name: and the shell cd'd there" "$tmp/work-b" "$out"
    has "$shell_name: and says which session" "right here" "$out"

    # zsh's echo reads backslashes. Four here are one in the plan: halved by the
    # quotes, then by printf %b.
    write_plan "here\t$tmp/work-b\t33333333-4444-5555-6666-777777777777\t\tplan\tfix C:\\\\new folder\n"
    out=$("$runner" -c "$source_line; mn" 2>&1)
    has "$shell_name: a backslash in a title is printed as one" 'fix C:\new folder' "$out"

    write_plan "window\t$tmp/work-a\t55555555-6666-7777-8888-999999999999\t\tbypassPermissions\t--\n"
    : > "$log"
    MN_TERM_RUN=1 "$runner" -c "$source_line; mn" >/dev/null 2>&1
    local waited=0
    while ! grep -q '^claude-args:' "$log" && [ "$waited" -lt 30 ]; do
        sleep 0.1; waited=$((waited + 1))
    done
    has "$shell_name: a title of -- leaves claude's flags as flags" \
        "claude-args: [--resume] [55555555-6666-7777-8888-999999999999] [--dangerously-skip-permissions]" \
        "$(cat "$log")"

    write_plan "here\t$tmp/work-b\t33333333-4444-5555-6666-777777777777\t\tsomeFutureMode\tnew mode\n"
    : > "$log"
    "$runner" -c "$source_line; mn" >/dev/null 2>&1
    hasnt "$shell_name: an unknown mode is not resumed as a bypass" \
        "dangerously-skip-permissions" "$(cat "$log")"
    write_plan "here\t$tmp/work-b\t33333333-4444-5555-6666-777777777777\t\t\tno mode\n"
    : > "$log"
    "$runner" -c "$source_line; mn" >/dev/null 2>&1
    has "$shell_name: but no mode recorded still is" \
        "dangerously-skip-permissions" "$(cat "$log")"

    local odd="$tmp/it's a \$dir"
    mkdir -p "$odd"
    # The substitution comes first: after a `;`, the exec before it would replace the
    # shell and hide the problem.
    local fwd_args="--add-dir '/my projects' --append-system-prompt '\$(touch $tmp/ran-it);x'"
    local want_args='[--add-dir] [/my projects] [--append-system-prompt] [$(touch '"$tmp"'/ran-it);x]'
    rm -f "$tmp/ran-it"

    if [ -n "$real_tmux" ]; then
        kill_tmux
        write_plan "wintmux\t$odd\t44444444-5555-6666-7777-888888888888\t\tdefault\todd one\n"
        : > "$log"
        "$runner" -c "$source_line; mn $fwd_args" >/dev/null 2>&1
        wait_for "claude-pwd:" "$log"
        seen=$(cat "$log")
        has "$shell_name: under tmux, an argument with a space stays one" "$want_args" "$seen"
        has "$shell_name: under tmux, the odd folder is where it starts" "claude-pwd: $odd" "$seen"
        kill_tmux
    else
        skip "$shell_name: arguments under tmux" "tmux is not installed"
    fi

    write_plan "window\t$odd\t55555555-6666-7777-8888-999999999999\t\tdefault\todd one\n"
    : > "$log"
    MN_TERM_RUN=1 "$runner" -c "$source_line; mn $fwd_args" >/dev/null 2>&1
    wait_for "claude-pwd:" "$log"
    seen=$(cat "$log")
    has "$shell_name: in a window, an argument with a space stays one" "$want_args" "$seen"
    has "$shell_name: in a window, the odd folder is where it starts" "claude-pwd: $odd" "$seen"
    if [ -e "$tmp/ran-it" ]; then
        bad "$shell_name: nothing in an argument is run" "the \$(touch) inside an argument ran"
    else
        ok "$shell_name: nothing in an argument is run"
    fi

    write_plan "$BYPASS_PLAN"
    : > "$log"
    "$runner" -c "$source_line; mn --permission-mode=plan" >/dev/null 2>&1
    seen=$(grep '^claude-args:' "$log")
    has "$shell_name: --permission-mode=plan is passed on" "[--permission-mode=plan]" "$seen"
    hasnt "$shell_name: and the recorded bypass is not added to it" "[--dangerously-skip-permissions]" "$seen"
    : > "$log"
    "$runner" -c "$source_line; mn --permission-mode plan" >/dev/null 2>&1
    seen=$(grep '^claude-args:' "$log")
    hasnt "$shell_name: nor to the two-word form" "[--dangerously-skip-permissions]" "$seen"
    : > "$log"
    "$runner" -c "$source_line; mn" >/dev/null 2>&1
    has "$shell_name: with nothing asked, the recorded bypass comes back" \
        "[--dangerously-skip-permissions]" "$(grep '^claude-args:' "$log")"

    write_plan "$HERE_PLAN"
    : > "$log"
    out=$("$runner" -c "$source_line; mn --no-splash --verbose" 2>&1)
    seen=$(cat "$log")
    has "$shell_name: unknown flags go through to claude" "--verbose" "$seen"
    hasnt "$shell_name: our own flags do not" "--no-splash" "$seen"

    : > "$log"; : > "$log.mn"
    out=$("$runner" -c "$source_line; mn --no-mouse --verbose" 2>&1)
    seen=$(cat "$log")
    has "$shell_name: --no-mouse reaches mnemosyne" "[--no-mouse]" "$(cat "$log.mn")"
    hasnt "$shell_name: and is not handed to claude" "--no-mouse" "$seen"

    write_plan "up to date on 0.4.14 (latest is v0.4.14)\n"
    : > "$log"; : > "$log.mn"
    out=$("$runner" -c "$source_line; mn --check-update" 2>&1)
    has "$shell_name: an answer is shown to you" "up to date on 0.4.14 (latest is v0.4.14)" "$out"
    hasnt "$shell_name: and not read as a plan" "folder gone" "$out"

    write_plan "sessions  4\n"
    : > "$log"; : > "$log.mn"
    out=$("$runner" -c "$source_line; mn --stats" 2>&1)
    seen=$(cat "$log")
    has "$shell_name: --stats reaches mnemosyne" "[--stats]" "$(cat "$log.mn")"
    has "$shell_name: and its answer is shown" "sessions  4" "$out"
    hasnt "$shell_name: and claude is not started" "claude" "$seen"

    : > "$log"; : > "$log.mn"
    out=$("$runner" -c "$source_line; mn --search 'connection reset' --search-mode tool" 2>&1)
    has "$shell_name: a search keeps its words together" \
        "[--search] [connection reset] [--search-mode] [tool]" "$(cat "$log.mn")"
    hasnt "$shell_name: and starts nothing" "claude" "$(cat "$log")"

    : > "$log.mn"
    "$runner" -c "$source_line; mn --list --verbose" >/dev/null 2>&1
    has "$shell_name: nothing is quietly dropped from a report" "[--list] [--verbose]" "$(cat "$log.mn")"

    # older fish reads `case --help` as asking for help on `case`
    : > "$log.mn"
    "$runner" -c "$source_line; mn --help" >/dev/null 2>&1
    has "$shell_name: --help is mnemosyne's" "[--help]" "$(cat "$log.mn")"

    out=$(MN_STUB_EXIT=2 "$runner" -c "$source_line; mn --stats || echo failure-came-through" 2>&1)
    has "$shell_name: a report that fails, fails" "failure-came-through" "$out"

    write_plan ""
    out=$(MN_STUB_EXIT=2 "$runner" -c "$source_line; mn --restore abc || echo failure-came-through" 2>&1)
    has "$shell_name: a refused plan fails too" "failure-came-through" "$out"
    out=$("$runner" -c "$source_line; mn && echo success-came-through" 2>&1)
    has "$shell_name: and quitting the browser is still success" "success-came-through" "$out"

    write_plan "something the wrapper has never seen\n"
    : > "$log"
    out=$("$runner" -c "$source_line; mn" 2>&1)
    has "$shell_name: an unknown line is printed" "something the wrapper has never seen" "$out"
    hasnt "$shell_name: and not taken for a session" "folder gone" "$out"
    hasnt "$shell_name: nor opened" "term:" "$(cat "$log")"
}

# `shell -c` has no job control. An interactive zsh runs the process substitution
# in its own process group, where the browser is stopped as it sets up the terminal.
interactive() {
    local shell_name=$1 typed=$2
    shift 2
    write_plan ""
    local got
    got=$(MN_STUB_TTY=1 python3 - "$typed" "$@" <<'PY'
import os, pty, select, signal, sys, time
typed, argv = sys.argv[1], sys.argv[2:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(argv[0], argv)
# fish waits for the terminal to answer these before it reads anything typed.
answers = {b"\x1b[0c": b"\x1b[?62;22c", b"\x1b[c": b"\x1b[?62;22c", b"\x1b[6n": b"\x1b[1;1R"}
seen, end, sent, started = b"", time.time() + 8, False, time.time()
while time.time() < end and b"mn-came-back-0" not in seen:
    if select.select([fd], [], [], 0.1)[0]:
        try:
            got = os.read(fd, 65536)
        except OSError:
            break
        seen += got
        for ask, say in answers.items():
            for _ in range(got.count(ask)):
                os.write(fd, say)
    if not sent and time.time() - started > 1.0:
        os.write(fd, typed.encode() + b"\r")
        sent = True
print("came back" if b"mn-came-back-0" in seen else "hung")
os.system(f"pkill -9 -s {pid} 2>/dev/null")
PY
)
    has "$shell_name typed into: mn comes back" "came back" "$got"
}

printf 'shell wrapper self-test\n'

run_shell bash "source $root/shell/mn.bash" bash

if command -v zsh >/dev/null 2>&1; then
    run_shell zsh "source $root/shell/mn.bash" zsh bash
else
    printf '\nzsh\n'
    skip "zsh with mn.bash" "zsh is not installed"
fi

if command -v fish >/dev/null 2>&1; then
    run_shell fish "source $root/shell/mn.fish" fish
else
    printf '\nfish\n'
    skip "fish wrapper" "fish is not installed"
fi

printf '\ntyped into\n'
interactive bash "source $root/shell/mn.bash; mn; echo mn-came-back-\$?" bash --norc --noprofile -i
if command -v zsh >/dev/null 2>&1; then
    interactive zsh "source $root/shell/mn.bash; mn; echo mn-came-back-\$?" zsh -f -i
fi
if command -v fish >/dev/null 2>&1; then
    interactive fish "source $root/shell/mn.fish; mn; echo mn-came-back-\$status" fish --no-config -i
fi

printf '\n%d checks, %d failed, %d skipped\n' "$checks" "$fails" "$skips"
[ "$fails" -eq 0 ]
