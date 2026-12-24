//! A Claude process has no session id in its environment. `--resume <uuid>` on its
//! command line names the session; without it, the most recent session in the
//! process's folder is a guess.

use std::collections::HashMap;

#[derive(Debug, Clone)]
pub struct Proc {
    pub pid: i32,
    pub cwd: String,
    pub resume_id: Option<String>,
    pub model: Option<String>,
    pub under_wsx: bool,
}

fn looks_like_uuid(s: &str) -> bool {
    s.len() == 36
        && s.as_bytes().iter().enumerate().all(|(i, c)| match i {
            8 | 13 | 18 | 23 => *c == b'-',
            _ => c.is_ascii_hexdigit(),
        })
}

/// Detection walks `/proc`, so elsewhere the caller has to say it is unavailable
/// instead of showing nothing running.
pub const fn detection_supported() -> bool {
    cfg!(target_os = "linux")
}

/// `-r` with no argument opens Claude's own picker, so a value counts only when it
/// looks like a session id. `--fork-session` gives the fork an id of its own, so
/// the session it resumes is not running.
pub fn parse_claude_args(args: &[String]) -> (Option<String>, Option<String>) {
    let mut resume_id = None;
    let mut session_id = None;
    let mut fork = false;
    let mut model = None;
    let uuid = |v: Option<&str>| v.filter(|v| looks_like_uuid(v)).map(str::to_string);
    for (i, a) in args.iter().enumerate() {
        let a = a.as_str();
        let next = args.get(i + 1).map(|s| s.as_str());
        match a {
            "--resume" | "-r" => resume_id = uuid(next).or(resume_id),
            "--session-id" => session_id = uuid(next).or(session_id),
            "--fork-session" => fork = true,
            "--model" => {
                if let Some(v) = next {
                    model = Some(v.to_string());
                }
            }
            _ => {
                if let Some(v) = a.strip_prefix("--resume=") {
                    resume_id = uuid(Some(v)).or(resume_id);
                } else if let Some(v) = a.strip_prefix("--session-id=") {
                    session_id = uuid(Some(v)).or(session_id);
                } else if let Some(v) = a.strip_prefix("--model=") {
                    model = Some(v.to_string());
                }
            }
        }
    }
    let id = session_id.or(if fork { None } else { resume_id });
    (id, model)
}

/// The command name is in parentheses and can contain spaces and parentheses; only
/// the last `)` ends it.
fn ppid_from_stat(stat: &str) -> Option<i32> {
    let after = stat.rsplit_once(')')?.1;
    after.split_whitespace().nth(1)?.parse().ok()
}

/// The parent process, not the `WSX_*` variables: a `claude` run by hand in an
/// agent's shell inherits those, and wsx will not bring it back.
fn started_by_wsx(pid: i32) -> bool {
    std::fs::read_to_string(format!("/proc/{pid}/stat"))
        .ok()
        .and_then(|s| ppid_from_stat(&s))
        .and_then(|ppid| std::fs::read_to_string(format!("/proc/{ppid}/comm")).ok())
        .is_some_and(|comm| comm.trim() == "wsx")
}

pub fn scan_procs() -> Vec<Proc> {
    let mut out = Vec::new();
    if !detection_supported() {
        return out;
    }
    let Ok(rd) = std::fs::read_dir("/proc") else {
        return out;
    };
    let me = std::process::id() as i32;
    for e in rd.flatten() {
        let name = e.file_name();
        let Some(pid) = name.to_str().and_then(|s| s.parse::<i32>().ok()) else {
            continue;
        };
        if pid == me {
            continue;
        }
        let base = format!("/proc/{pid}");
        let Ok(raw) = std::fs::read(format!("{base}/cmdline")) else {
            continue;
        };
        if raw.is_empty() {
            continue;
        }
        let args: Vec<String> = raw
            .split(|b| *b == 0)
            .filter(|s| !s.is_empty())
            .map(|s| String::from_utf8_lossy(s).into_owned())
            .collect();
        if args.is_empty() {
            continue;
        }
        let exe = args[0].rsplit('/').next().unwrap_or("");
        if exe != "claude" {
            continue;
        }

        let (resume_id, model) = parse_claude_args(&args);

        let cwd = std::fs::read_link(format!("{base}/cwd"))
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default();

        out.push(Proc {
            pid,
            cwd,
            resume_id,
            model,
            under_wsx: started_by_wsx(pid),
        });
    }
    out
}

pub struct LiveMap {
    pub by_id: HashMap<String, Proc>,
    pub by_cwd: HashMap<String, Proc>,
    pub count: usize,
    pub supported: bool,
}

impl LiveMap {
    /// Pids, not a count: one session ending as another starts leaves the count as it
    /// was.
    pub fn fingerprint(&self) -> u64 {
        let mut pids: Vec<i32> = self
            .by_id
            .values()
            .chain(self.by_cwd.values())
            .map(|p| p.pid)
            .collect();
        pids.sort_unstable();
        let mut h: u64 = 1469598103934665603; // FNV-1a
        for pid in pids {
            for b in pid.to_le_bytes() {
                h ^= b as u64;
                h = h.wrapping_mul(1099511628211);
            }
        }
        h
    }
}

pub fn live_map() -> LiveMap {
    let procs = scan_procs();
    let count = procs.len();
    let mut by_id = HashMap::new();
    let mut by_cwd = HashMap::new();
    for p in procs {
        match &p.resume_id {
            Some(id) => {
                by_id.insert(id.clone(), p);
            }
            None => {
                if !p.cwd.is_empty() {
                    by_cwd.insert(p.cwd.clone(), p);
                }
            }
        }
    }
    LiveMap {
        by_id,
        by_cwd,
        count,
        supported: detection_supported(),
    }
}

pub const TMUX_PREFIX: &str = "mn-";

pub fn tmux_name(session_id: &str) -> String {
    let short: String = session_id.chars().take(8).collect();
    format!("{TMUX_PREFIX}{short}")
}

#[derive(Debug, Clone)]
pub struct Pane {
    pub session: String,
    pub pid: i32,
    pub start_command: String,
}

/// Bounded, because a stopped or wedged tmux server never answers. `-u` because
/// tmux 3.6 prints a tab as `_` to a client without a UTF-8 locale.
pub fn tmux_panes() -> Vec<Pane> {
    let deadline = std::time::Instant::now() + std::time::Duration::from_millis(500);
    let Ok(out) = crate::wsx::run(
        &["tmux"],
        &[
            "-u",
            "list-panes",
            "-a",
            "-F",
            "#{session_name}\t#{pane_pid}\t#{pane_start_command}",
        ],
        deadline,
        crate::wsx::Keep::Stdout,
    ) else {
        return Vec::new();
    };
    parse_panes(&out)
}

fn parse_panes(out: &str) -> Vec<Pane> {
    out.lines()
        .filter_map(|l| {
            let mut f = l.splitn(3, '\t');
            let (session, pid, cmd) = (f.next()?, f.next()?, f.next().unwrap_or(""));
            Some(Pane {
                session: session.to_string(),
                pid: pid.trim().parse().ok()?,
                start_command: cmd.to_string(),
            })
        })
        .collect()
}

/// By command, not by name: a tmux session can be called anything.
pub fn by_session_id<'a>(panes: impl IntoIterator<Item = &'a Pane>) -> HashMap<String, String> {
    let mut out = HashMap::new();
    for p in panes {
        if let Some(id) = resume_id_in(&p.start_command) {
            out.entry(id).or_insert_with(|| p.session.clone());
        }
    }
    out
}

pub fn resume_id_in(cmd: &str) -> Option<String> {
    let words: Vec<String> = cmd
        .split([' ', '"', '\''])
        .filter(|w| !w.is_empty())
        .map(|w| w.to_string())
        .collect();
    parse_claude_args(&words).0
}

/// tmux reads `:` and `.` in a name as target syntax.
pub fn clean_tmux_name(raw: &str) -> String {
    let mut out: String = raw
        .trim()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '-'
            }
        })
        .collect();
    while out.starts_with('-') {
        out.remove(0);
    }
    while out.ends_with('-') {
        out.pop();
    }
    out.truncate(32);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn map_of(procs: Vec<Proc>) -> LiveMap {
        let count = procs.len();
        let mut by_id = HashMap::new();
        let mut by_cwd = HashMap::new();
        for p in procs {
            match &p.resume_id {
                Some(id) => {
                    by_id.insert(id.clone(), p);
                }
                None => {
                    by_cwd.insert(p.cwd.clone(), p);
                }
            }
        }
        LiveMap {
            by_id,
            by_cwd,
            count,
            supported: true,
        }
    }

    fn proc(pid: i32, id: &str) -> Proc {
        Proc {
            pid,
            cwd: format!("/home/u/{id}"),
            resume_id: Some(id.to_string()),
            model: None,
            under_wsx: false,
        }
    }

    #[test]
    fn the_parent_is_read_past_a_command_name_with_parentheses_in_it() {
        assert_eq!(
            ppid_from_stat("123 (claude) S 11830 123 123 0"),
            Some(11830)
        );
        assert_eq!(
            ppid_from_stat("123 (odd) name (x)) S 77 123 123 0"),
            Some(77),
            "only the last parenthesis closes the name"
        );
        assert_eq!(ppid_from_stat("garbage"), None);
        assert_eq!(ppid_from_stat(""), None);
    }

    #[test]
    fn this_test_was_not_started_by_wsx() {
        // Its parent is cargo, even in a wsx agent's terminal.
        assert!(!started_by_wsx(std::process::id() as i32));
    }

    #[test]
    fn swapping_one_session_for_another_is_a_change() {
        let a = map_of(vec![proc(1, "one"), proc(2, "two")]);
        let b = map_of(vec![proc(1, "one"), proc(3, "three")]);
        assert_eq!(
            a.count, b.count,
            "the count is exactly what does not change"
        );
        assert_ne!(
            a.fingerprint(),
            b.fingerprint(),
            "the change went unnoticed"
        );
    }

    #[test]
    fn the_same_set_in_a_different_order_is_not_a_change() {
        let a = map_of(vec![proc(7, "one"), proc(9, "two")]);
        let b = map_of(vec![proc(9, "two"), proc(7, "one")]);
        assert_eq!(a.fingerprint(), b.fingerprint(), "a redraw for nothing");
    }

    #[test]
    fn a_session_is_recognised_whatever_its_tmux_session_is_called() {
        let cmd =
            "\"exec claude --resume 026bcdb5-8d88-4ad7-9f23-58649bf4f353 --model claude-opus-5\"";
        assert_eq!(
            resume_id_in(cmd).as_deref(),
            Some("026bcdb5-8d88-4ad7-9f23-58649bf4f353")
        );
        assert_eq!(resume_id_in("\"exec claude\""), None);
        assert_eq!(resume_id_in(""), None);
    }

    #[test]
    fn a_fork_is_not_the_session_it_was_forked_from() {
        let id = "026bcdb5-8d88-4ad7-9f23-58649bf4f353";
        let other = "11112222-3333-4444-5555-666677778888";
        let v = |s: &str| s.split(' ').map(str::to_string).collect::<Vec<_>>();
        assert_eq!(
            parse_claude_args(&v(&format!("claude --resume {id} --fork-session"))).0,
            None
        );
        assert_eq!(
            parse_claude_args(&v(&format!("claude --session-id {other}")))
                .0
                .as_deref(),
            Some(other)
        );
        assert_eq!(
            parse_claude_args(&v(&format!(
                "claude --resume {id} --fork-session --session-id={other}"
            )))
            .0
            .as_deref(),
            Some(other)
        );
        assert_eq!(
            parse_claude_args(&v(&format!("claude --resume {id}")))
                .0
                .as_deref(),
            Some(id)
        );
    }

    #[test]
    fn panes_are_read_with_their_pid_and_whole_command() {
        let out = "work\t12825\t/home/u/.local/bin/claude --resume 026bcdb5-8d88-4ad7-9f23-58649bf4f353 --model x\n\
                   wsx-mnemosyne-mn-bug-hunt\t395298\tclaude --continue --settings \"{\\\"a\\\":1}\"\tand a tab\n\
                   garbage line\n";
        let panes = parse_panes(out);
        assert_eq!(panes.len(), 2);
        assert_eq!(panes[1].pid, 395298);
        assert!(panes[1].start_command.ends_with("and a tab"));
        let ids = by_session_id(&panes);
        assert_eq!(ids["026bcdb5-8d88-4ad7-9f23-58649bf4f353"], "work");
        assert_eq!(ids.len(), 1);
    }

    #[test]
    fn a_chosen_tmux_name_is_one_tmux_can_address() {
        assert_eq!(clean_tmux_name("eft work"), "eft-work");
        assert_eq!(clean_tmux_name("a:b.c"), "a-b-c");
        assert_eq!(clean_tmux_name("  --trimmed--  "), "trimmed");
        assert_eq!(clean_tmux_name(""), "");
        assert_eq!(clean_tmux_name("!!!"), "");
        assert!(clean_tmux_name(&"x".repeat(80)).chars().count() <= 32);
    }

    #[test]
    fn tmux_names_are_namespaced_and_short() {
        let n = tmux_name("026bcdb5-8d88-4ad7-9f23-58649bf4f353");
        assert_eq!(n, "mn-026bcdb5");
        assert!(n.starts_with(TMUX_PREFIX));
    }

    fn argv(s: &str) -> Vec<String> {
        s.split_whitespace().map(|x| x.to_string()).collect()
    }

    #[test]
    fn a_resumed_session_is_identified_exactly() {
        let (id, model) = parse_claude_args(&argv(
            "claude --resume 026bcdb5-8d88-4ad7-9f23-58649bf4f353 --model claude-opus-5",
        ));
        assert_eq!(id.as_deref(), Some("026bcdb5-8d88-4ad7-9f23-58649bf4f353"));
        assert_eq!(model.as_deref(), Some("claude-opus-5"));
    }

    #[test]
    fn the_equals_form_works_too() {
        let (id, model) = parse_claude_args(&argv(
            "claude --resume=026bcdb5-8d88-4ad7-9f23-58649bf4f353 --model=qwen3.8-27b",
        ));
        assert!(id.is_some());
        assert_eq!(model.as_deref(), Some("qwen3.8-27b"));
    }

    #[test]
    fn a_bare_dash_r_does_not_swallow_the_next_flag() {
        let (id, _) = parse_claude_args(&argv("claude --dangerously-skip-permissions -r"));
        assert_eq!(id, None);
        let (id, _) = parse_claude_args(&argv("claude -r --dangerously-skip-permissions"));
        assert_eq!(id, None, "swallowed a flag as a session id");
    }

    #[test]
    fn a_plain_claude_has_nothing_to_identify_it() {
        let (id, model) = parse_claude_args(&argv("claude"));
        assert!(id.is_none() && model.is_none());
    }

    #[test]
    fn only_real_uuids_are_accepted_as_resume_targets() {
        assert!(looks_like_uuid("026bcdb5-8d88-4ad7-9f23-58649bf4f353"));
        assert!(!looks_like_uuid("026bcdb5-8d88-4ad7-9f23-58649bf4f35"));
        assert!(!looks_like_uuid("not-a-uuid-at-all-really-nope-nope-x"));
        assert!(!looks_like_uuid(""));
        assert!(!looks_like_uuid("--dangerously-skip-permissions"));
    }
}
