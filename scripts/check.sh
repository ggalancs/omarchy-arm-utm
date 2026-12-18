#!/bin/bash
# Every check there is. CI runs this same file, by hand only.
set -euo pipefail
cd "$(dirname "$0")/.."
kind() { git ls-files | while read -r f; do [ ! -f "$f" ] || ! head -1 "$f" | grep -qE "^#!.*$1" || echo "$f"; done; }
kind bash | while read -r f; do bash -n "$f"; shellcheck -S warning "$f"; done
kind python3 | while read -r f; do python3 -c 'import sys; compile(open(sys.argv[1]).read(), sys.argv[1], "exec")' "$f"; done
bash tests/test-utm-layer.sh
python3 tests/test-utm-session.py
echo "All checks passed"
