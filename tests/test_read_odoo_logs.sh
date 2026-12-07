#!/usr/bin/env bash
set -o pipefail
# Category: Test
# Description: scripts/read-odoo-logs.sh: verifies block-based level filtering (tail, tail-before,
#              read-history) and full-block error scanning (scan-errors) from timestamp to next timestamp.
# Usage: ./tests/test_read_odoo_logs.sh
# Dependencies: bash, python3

readonly C_RESET="\033[0m" C_PASS="\033[0;32m" C_FAIL="\033[0;31m" C_INFO="\033[0;34m"
REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
passed=0 failed=0
pass() { echo -e "${C_PASS}  [PASS] $1${C_RESET}"; passed=$((passed + 1)); }
fail() { echo -e "${C_FAIL}  [FAIL] $1${C_RESET}"; failed=$((failed + 1)); }
section() { echo -e "${C_INFO}== $1 ==${C_RESET}"; }
check_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected '$2', got '$3'"; fi; }
command -v python3 >/dev/null 2>&1 || { echo "Missing dependency: python3" >&2; exit 3; }

T=$(mktemp -d "${TMPDIR:-/tmp}/test_read_odoo_logs.XXXXXX") || exit 3
trap 'rm -rf "$T"' EXIT

DEP="$T/opt/my-dep"
LOG_DIR="$T/logs"
mkdir -p "$DEP/scripts" "$LOG_DIR/my-dep.log-old"
cp "$REPO/scripts/read-odoo-logs.sh" "$DEP/scripts/"
chmod 755 "$DEP/scripts/read-odoo-logs.sh"

cat > "$DEP/.env" <<ENV
SERVICE_NAME=my-dep
ODOO_LOG_DIR_SERVICE=$LOG_DIR
ENV

LOG_FILE="$LOG_DIR/my-dep.log"
python3 - "$LOG_FILE" <<'PY'
import sys

log_path = sys.argv[1]
lines = [
    "2026-12-07 10:00:01,100 1 INFO db odoo.http: request start",
    "2026-12-07 10:00:02,200 1 ERROR db odoo.sql_db: bad query: SELECT * FROM missing_tbl",
    "Traceback (most recent call last):",
    '  File "/opt/odoo/sql_db.py", line 332, in execute',
    "    res = self._obj.execute(query, params)",
    'psycopg2.errors.UndefinedTable: relation "missing_tbl" does not exist',
    "LINE 1: SELECT * FROM missing_tbl",
    "2026-12-07 10:00:03,300 1 WARNING db odoo.addons.sale: deprecated call",
    "  warning detail line 1",
    "  warning detail line 2",
    "2026-12-07 10:00:04,400 1 CRITICAL db odoo.service.server: fatal worker crash",
]
# Add > 100 continuation lines to CRITICAL to verify no 80-line truncation
for i in range(1, 106):
    lines.append(f"  critical stack frame {i:03d}")
lines.append("2026-12-07 10:00:05,500 1 INFO db odoo.http: request end")

with open(log_path, "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")
PY

section "tail level filtering returns full blocks"
OUT_ERR=$("$DEP/scripts/read-odoo-logs.sh" tail --source odoo --level ERROR)
python3 - "$OUT_ERR" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
lines = d["lines"]
assert len(lines) == 6, f"Expected 6 lines, got {len(lines)}: {lines}"
assert lines[0].startswith("2026-12-07 10:00:02,200 1 ERROR"), lines[0]
assert lines[-1] == "LINE 1: SELECT * FROM missing_tbl", lines[-1]
PY
check_eq "tail --level ERROR full block" 0 "$?"

OUT_WARN=$("$DEP/scripts/read-odoo-logs.sh" tail --source odoo --level WARNING)
python3 - "$OUT_WARN" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
lines = d["lines"]
assert len(lines) == 3, f"Expected 3 lines, got {len(lines)}: {lines}"
assert lines[0].startswith("2026-12-07 10:00:03,300 1 WARNING"), lines[0]
assert lines[-1] == "  warning detail line 2", lines[-1]
PY
check_eq "tail --level WARNING full block" 0 "$?"

OUT_CRIT=$("$DEP/scripts/read-odoo-logs.sh" tail --source odoo --level CRITICAL)
python3 - "$OUT_CRIT" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
lines = d["lines"]
assert len(lines) == 106, f"Expected 106 lines, got {len(lines)}"
assert lines[0].startswith("2026-12-07 10:00:04,400 1 CRITICAL"), lines[0]
assert lines[-1] == "  critical stack frame 105", lines[-1]
PY
check_eq "tail --level CRITICAL full block (>100 lines)" 0 "$?"

section "read-history level filtering returns full blocks"
OUT_HIST=$("$DEP/scripts/read-odoo-logs.sh" read-history --source odoo --file active --level ERROR)
python3 - "$OUT_HIST" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["total_matched"] == 6, d
assert len(d["lines"]) == 6, d
assert d["lines"][-1] == "LINE 1: SELECT * FROM missing_tbl"
PY
check_eq "read-history --level ERROR full block" 0 "$?"

section "tail incremental offset across split traceback"
SPLIT_LOG="$LOG_DIR/split.log"
cp "$LOG_FILE" "$SPLIT_LOG"
# Create a partial write ending mid-ERROR block
cat > "$LOG_FILE" <<'LOG'
2026-12-07 10:00:01,000 1 INFO db odoo.http: ok
2026-12-07 10:00:02,000 1 ERROR db odoo.sql_db: split error
Traceback (most recent call last):
LOG
OUT_P1=$("$DEP/scripts/read-odoo-logs.sh" tail --source odoo --level ERROR)
INODE=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["inode"])' "$OUT_P1")
OFFSET=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["offset"])' "$OUT_P1")
# Now append the rest of the traceback + next INFO line
cat >> "$LOG_FILE" <<'LOG'
  File "a.py", line 10
ValueError: split boom
2026-12-07 10:00:03,000 1 INFO db odoo.http: recovered
LOG
OUT_P2=$("$DEP/scripts/read-odoo-logs.sh" tail --source odoo --level ERROR --inode "$INODE" --offset "$OFFSET")
python3 - "$OUT_P2" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["lines"] == ['  File "a.py", line 10', 'ValueError: split boom'], d["lines"]
PY
check_eq "incremental tail keeps continuation of preceding ERROR" 0 "$?"

section "scan-errors captures full block (>80 lines) until next timestamp"
cp "$SPLIT_LOG" "$LOG_FILE"
OUT_SCAN=$("$DEP/scripts/read-odoo-logs.sh" scan-errors)
python3 - "$OUT_SCAN" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
by_sev = {inc["severity"]: inc for inc in d["incidents"]}
err_snip = by_sev["error"]["snippet"].splitlines()
assert len(err_snip) == 6, f"Expected 6 lines in error snippet, got {len(err_snip)}"
assert err_snip[-1] == "LINE 1: SELECT * FROM missing_tbl", err_snip[-1]

crit_snip = by_sev["critical"]["snippet"].splitlines()
assert len(crit_snip) == 106, f"Expected 106 lines in critical snippet, got {len(crit_snip)}"
assert crit_snip[-1] == "  critical stack frame 105", crit_snip[-1]
PY
check_eq "scan-errors captures full >80 line snippet" 0 "$?"

echo ""
echo "Passed: $passed, Failed: $failed"
[ "$failed" -eq 0 ]
