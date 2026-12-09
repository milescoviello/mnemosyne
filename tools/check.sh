#!/bin/bash
# Everything CI runs. Needs fish, tmux and zsh for the shell wrapper tests. Run before every push.
set -euo pipefail
cd "$(dirname "$0")/.."
cargo fmt --check
cargo clippy --all-targets -- -D warnings
cargo test
cargo build --release
tools/shell-selftest.sh
tools/install-selftest.sh
python3 tools/plan-smoke.py
echo "check: ok"
