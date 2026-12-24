#!/usr/bin/env python3
"""Check that the plan printed on stdout is clean enough for a shell to parse.

    python3 tools/plan-smoke.py [path-to-binary]

The interface is drawn on stderr and the chosen session printed on stdout, where a shell
function captures it. Anything else on stdout breaks resuming, and only on a real terminal:
the kitty keyboard protocol probe, for one, writes to stdout. So this drives the real binary
on a real pty with invented sessions.
"""

import os
import pty
import struct
import json
import select
import shutil
import signal as signals
import subprocess
import sys
import tempfile
import fcntl
import termios
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)


def run(binary, home, keys, rows=24, cols=130, timeout=40, extra_env=None, signal=None):
    """Drive the TUI, returning (stdout, what it drew, exit code).

    The first index build is slow on a CI runner, so keys wait for the interface to appear. A
    thread drains the pty throughout: read only between keys, a full pipe buffer deadlocks it.
    """
    main_fd, worker = pty.openpty()
    fcntl.ioctl(worker, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    env = dict(os.environ, HOME=home, TERM="xterm-256color")
    if extra_env:
        env.update(extra_env)
    proc = subprocess.Popen(
        [binary, "--no-splash", "--no-update"],
        stdin=worker, stderr=worker, stdout=subprocess.PIPE,
        close_fds=True, env=env,
    )
    os.close(worker)

    drew = bytearray()
    done = threading.Event()

    def drain():
        while not done.is_set():
            r, _, _ = select.select([main_fd], [], [], 0.1)
            if not r:
                continue
            try:
                chunk = os.read(main_fd, 65536)
            except OSError:
                return
            if not chunk:
                return
            drew.extend(chunk)

    reader = threading.Thread(target=drain, daemon=True)
    reader.start()

    # The wordmark never appears as one string: every letter is its own colour span.
    # The headings and the footer are drawn whole.
    def drawn():
        raw = bytes(drew)
        return b"FOLDER" in raw or b"resume" in raw

    deadline = time.time() + timeout
    while time.time() < deadline and not drawn():
        time.sleep(0.1)
    appeared = drawn()

    for k in keys:
        os.write(main_fd, k.encode())
        time.sleep(0.5)
    if signal is not None:
        proc.send_signal(signal)

    try:
        out, _ = proc.communicate(timeout=timeout)
        code = proc.returncode
    except subprocess.TimeoutExpired:
        proc.kill()
        out, _ = proc.communicate()
        code = -1
    done.set()
    reader.join(timeout=2)
    os.close(main_fd)

    screen = bytes(drew).decode(errors="replace")
    if not appeared:
        screen = "[the interface never drew a frame]\n" + screen
    return out.decode(errors="replace"), screen, code


def check_running_in_tmux(binary, env, session, check):
    """A chat whose claude only tmux knows about is not opened again.

    LC_ALL=C because tmux 3.6 prints a tab as `_` to a client without a UTF-8 locale.
    """
    with tempfile.TemporaryDirectory() as sockets:
        env = dict(env, TMUX_TMPDIR=sockets, LC_ALL="C")
        env.pop("TMUX", None)
        subprocess.run(["tmux", "new-session", "-d", "-s", "work",
                        "sh", "-c", "exec sleep 60", "claude", "--resume", session], env=env, check=True)
        try:
            out = subprocess.run([binary, "--restore", "50"], env=env, capture_output=True, text=True).stdout
        finally:
            subprocess.run(["tmux", "kill-server"], env=env)
    restored = [l.split("\t")[2] for l in out.splitlines() if l.startswith("wintmux\t")]
    check("a chat running in tmux is not restored", bool(restored) and session not in restored, repr(restored))


def main():
    binary = sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "target/release/mnemosyne")
    if not os.path.exists(binary):
        raise SystemExit(f"no binary at {binary} — cargo build --release first")

    home = "/tmp/mnemosyne-plan-smoke"
    subprocess.run([sys.executable, os.path.join(HERE, "demo-corpus.py"), home],
                   check=True, stdout=subprocess.DEVNULL)

    failures = []
    context = {"screen": "", "code": 0}

    def check(what, ok, detail=""):
        print(f"  {'ok  ' if ok else 'FAIL'} {what}")
        if not ok:
            failures.append(f"{what}: {detail}")

    def drive(keys):
        plan, screen, code = run(binary, home, keys)
        context["screen"], context["code"] = screen, code
        check(f"it exited cleanly after {keys!r}", code == 0, f"exit {code}")
        return plan

    plan = drive(["\r"])
    check("stdout carries no escape sequences", "\x1b" not in plan, repr(plan[:120]))
    check("one line for one session", len(plan.rstrip("\n").splitlines()) == 1, repr(plan))
    fields = plan.rstrip("\n").split("\t")
    check("seven tab-separated fields", len(fields) == 7, f"{len(fields)}: {fields}")
    check("it starts with a mode the shell knows",
          fields[0] in ("here", "window", "tmux", "wintmux"), fields[0] if fields else "")
    check("the folder is a real path", fields[1].startswith("/") if len(fields) > 1 else False,
          fields[1] if len(fields) > 1 else "")
    check("the session id looks like one",
          len(fields[2]) == 36 if len(fields) > 2 else False,
          fields[2] if len(fields) > 2 else "")

    plan = drive(["\x14", "eft work!", "\r"])
    check("naming a tmux session keeps stdout clean", "\x1b" not in plan, repr(plan[:120]))
    fields = plan.rstrip("\n").split("\t")
    check("the mode is tmux", fields[0] == "tmux" if fields else False, repr(fields[:1]))
    check("the chosen name comes through, made safe for tmux",
          fields[-1] == "eft-work" if fields else False, repr(fields[-1:]))

    plan = drive(["\x14", "\r"])
    fields = plan.rstrip("\n").split("\t")
    check("an empty name is left empty for the shell to fill in",
          fields[-1] == "" if fields else False, repr(fields[-1:]))

    plan = drive(["q"])
    check("quitting prints nothing", plan.strip() == "", repr(plan[:120]))

    _, screen, code = run(binary, home, [], timeout=30,
                          extra_env={"MNEMOSYNE_PANIC_TEST": "1"})
    check("a panic exits, rather than hanging", code == 101, f"exit {code}")
    for what, seq in (("leaves the alternate screen", "\x1b[?1049l"),
                      ("pops the keyboard protocol", "\x1b[<1u"),
                      ("turns mouse reporting off", "\x1b[?1006l")):
        check(f"a panic {what}", seq in screen, "not found in the output")
    # Popped twice, the second comes off the shell's own keyboard-protocol stack.
    check("and pops it only once", screen.count("\x1b[<1u") == 1,
          f"{screen.count(chr(27) + '[<1u')} times")
    check("a panic still says what happened", "deliberate panic" in screen,
          repr(screen[-200:]))

    for s, name in ((signals.SIGTERM, "SIGTERM"), (signals.SIGHUP, "SIGHUP")):
        _, screen, code = run(binary, home, [], timeout=30, signal=s)
        check(f"{name} exits with its signal's status", code == 128 + s, f"exit {code}")
        check(f"and {name} leaves the alternate screen", "\x1b[?1049l" in screen, "not found")

    # resume_unwind, which carries a rayon worker's panic here, never calls the hook.
    _, screen, code = run(binary, home, [], timeout=30,
                          extra_env={"MNEMOSYNE_PANIC_TEST": "rayon"})
    check("a panic in a scan exits, rather than hanging", code == 101, f"exit {code}")
    check("and leaves the alternate screen", "\x1b[?1049l" in screen, "not found")
    check("and says what happened", "deliberate rayon panic" in screen, repr(screen[-200:]))

    # Only a panic on the thread that owns the terminal may put it back.
    _, screen, code = run(binary, home, ["", "q"], timeout=30,
                          extra_env={"MNEMOSYNE_PANIC_TEST": "background"})
    check("a panic behind the browser leaves it running", code == 0, f"exit {code}")
    leave = screen.find("\x1b[?1049l")
    said = screen.find("deliberate background panic")
    check("and it is said once the browser has closed",
          leave != -1 and said > leave, f"left at {leave}, said at {said}")

    env = dict(os.environ, HOME=home, MNEMOSYNE_NO_UPDATE="1")
    listed = subprocess.run([binary, "--list"], env=env, capture_output=True, text=True).stdout
    for line in listed.splitlines():
        f = line.split("\t")
        if len(f) >= 4 and f[3].startswith(home):
            os.makedirs(f[3], exist_ok=True)
    ws = os.path.join(home, ".claude/mnemosyne/workspace.json")
    if os.path.exists(ws):
        os.remove(ws)
    out = subprocess.run([binary, "--restore", "2"], env=env, capture_output=True, text=True).stdout
    opened = [l.split("\t")[2] for l in out.splitlines() if l.startswith("wintmux\t")]
    check("--restore 2 opens two", len(opened) == 2, repr(out[:200]))
    try:
        recorded = [e["id"] for e in json.load(open(ws))["current"]["sessions"]]
    except (OSError, KeyError, ValueError):
        recorded = []
    check("and records them as open", bool(opened) and all(i in recorded for i in opened),
          f"opened {opened}, recorded {recorded}")

    if shutil.which("tmux") and len(opened) == 2:
        check_running_in_tmux(binary, env, opened[0], check)

    print()
    if failures:
        print(f"{len(failures)} failed")
        for f in failures:
            print(f"  {f}")
        tail = context["screen"][-1500:]
        print("\n--- last thing the interface drew ---")
        print(tail)
        return 1
    print("plan output is clean")
    return 0


if __name__ == "__main__":
    sys.exit(main())
