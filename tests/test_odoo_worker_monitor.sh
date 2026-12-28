#!/usr/bin/env bash
set -o pipefail
# Category: Test
# Description: scripts/odoo-worker-monitor.sh: role detection, VMS vs limits, per-worker request counts, limit/timeout events, config drift and status cases, against a fake /proc and a fake Odoo log.
# Usage: ./tests/test_odoo_worker_monitor.sh
# Dependencies: bash, python3

readonly C_RESET="\033[0m" C_PASS="\033[0;32m" C_FAIL="\033[0;31m" C_INFO="\033[0;34m"
REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
passed=0 failed=0
pass() { echo -e "${C_PASS}  [PASS] $1${C_RESET}"; passed=$((passed + 1)); }
fail() { echo -e "${C_FAIL}  [FAIL] $1${C_RESET}"; failed=$((failed + 1)); }
section() { echo -e "${C_INFO}== $1 ==${C_RESET}"; }
check_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected '$2', got '$3'"; fi; }
# jget <json> <python expression over d>
jget() { printf '%s' "$1" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$2"; }
command -v python3 >/dev/null 2>&1 || { echo "Missing dependency: python3" >&2; exit 3; }

T=$(mktemp -d "${TMPDIR:-/tmp}/test_odoo_worker_monitor.XXXXXX") || exit 3
trap 'rm -rf "$T"' EXIT

DEP="$T/opt/my-dep"
PROC="$T/proc"
LOG="$T/logs/my-dep.log"
mkdir -p "$DEP/scripts" "$DEP/conf" "$T/logs"
cp "$REPO/scripts/odoo-worker-monitor.sh" "$DEP/scripts/"
chmod 755 "$DEP/scripts/odoo-worker-monitor.sh"
SCRIPT="$DEP/scripts/odoo-worker-monitor.sh"

cat > "$DEP/.env" <<ENV
SERVICE_NAME=my-dep
ODOO_LOG_DIR_SERVICE=$T/logs
WORKERS=2
MAX_CRON_THREADS=1
LIMIT_REQUEST=10000
MALLOC_ARENA_MAX=
ENV

NOW=1798000000
export WORKER_MONITOR_PROC_ROOT="$PROC" WORKER_MONITOR_MASTER_PID=100 WORKER_MONITOR_NOW=$NOW

# Fake /proc: master 100, http 101 (ctr 7), http 102 (ctr 8, older than the log), cron 103 (ctr 9),
# gevent 104 (ctr 10), a wkhtmltopdf grandchild 105 and an unrelated shell child 106 (both ignored).
python3 - "$PROC" "$LOG" "$NOW" <<'PY'
import os, sys
proc, log, now = sys.argv[1], sys.argv[2], int(sys.argv[3])
clk = os.sysconf('SC_CLK_TCK')
btime = now - 200000
os.makedirs(proc, exist_ok=True)
open(f'{proc}/stat', 'w').write(f'cpu 1 2 3\nbtime {btime}\n')
base = ['python', '/opt/odoo/odoo-base/odoo/odoo-bin', '-c', '/etc/odoo/odoo.conf',
        '--limit-memory-soft=1073741824', '--limit-memory-hard=2684354560', '--limit-request=8196',
        '--limit-time-cpu=2100', '--limit-time-real=2700', '--limit-time-real-cron=3600',
        f'--logfile={log}', '--workers=2', '--max-cron-threads=1']
gevent = ['python', '/opt/odoo/odoo-base/odoo/odoo-bin', 'gevent'] + base[2:]
def mk(pid, ppid, ctr, argv, started_ago, vms_kb, rss_kb, rlimit='unlimited', environ=None):
    d = f'{proc}/{pid}'
    os.makedirs(d, exist_ok=True)
    ticks = int((now - started_ago - btime) * clk)
    fields = ['S', str(ppid)] + ['0'] * 17 + [str(ticks), '0', '0']
    open(f'{d}/stat', 'w').write(f'{pid} (python3 (odoo)) ' + ' '.join(fields) + '\n')
    open(f'{d}/status', 'w').write(
        f'Name:\tpython3\nVmSize:\t{vms_kb} kB\nVmRSS:\t{rss_kb} kB\nNSpid:\t{pid}\t{ctr}\n')
    open(f'{d}/cmdline', 'wb').write(b'\0'.join(a.encode() for a in argv) + b'\0')
    open(f'{d}/limits', 'w').write(
        'Limit                     Soft Limit           Hard Limit           Units\n'
        f'Max address space         {rlimit:<21}unlimited            bytes\n')
    if environ is not None:
        open(f'{d}/environ', 'wb').write(b'\0'.join(f'{k}={v}'.encode() for k, v in environ.items()) + b'\0')
mk(100, 1, 1, base, 10000, 400000, 150000, environ={'MALLOC_ARENA_MAX': '2', 'PATH': '/usr/bin'})
mk(101, 100, 7, base, 3600, 950000, 300000, rlimit='2684354560')
mk(102, 100, 8, base, 10000, 500000, 200000, rlimit='2684354560')
mk(103, 100, 9, base, 3600, 600000, 250000)
mk(104, 100, 10, gevent, 3600, 700000, 180000)
mk(105, 101, 11, ['wkhtmltopdf', 'a.html', 'a.pdf'], 60, 100000, 50000)
mk(106, 100, 12, ['sh', '-c', 'true'], 60, 1000, 500)

from datetime import datetime, timezone
def ts(ago):
    return datetime.fromtimestamp(now - ago, timezone.utc).strftime('%Y-%m-%d %H:%M:%S') + ',123'
L = [
    f'{ts(7200)} 100 INFO ? odoo.service.server: HTTP service (werkzeug) running',
    f'{ts(7000)} 8 WARNING ? odoo.service.server: Worker (8) virtual memory limit (1100000000) reached.',
    f'{ts(5000)} 7 INFO db werkzeug: 1.2.3.4 - - "GET /old-pid-7 HTTP/1.1" 200 - 1 0.01 0.02',
    f'{ts(3600)} 7 INFO ? odoo.service.server: Worker WorkerHTTP (7) alive',
    f'{ts(3600)} 9 INFO ? odoo.service.server: Worker WorkerCron (9) alive',
    f'{ts(3500)} 7 INFO db werkzeug: 1.2.3.4 - - "GET /web HTTP/1.1" 200 - 1 0.01 0.02',
    f'{ts(3400)} 8 INFO db werkzeug: 1.2.3.4 - - "GET /web HTTP/1.1" 200 - 1 0.01 0.02',
    f'{ts(3300)} 10 INFO db werkzeug: 1.2.3.4 - - "GET /websocket HTTP/1.1" 101 - 1 0.01 0.02',
    f'{ts(2900)} 7 INFO db werkzeug: 1.2.3.4 - - "POST /web/dataset/call_kw HTTP/1.1" 200 - 5 0.1 0.2',
    f'{ts(2800)} 8 WARNING ? odoo.service.server: Worker (8) virtual memory limit (1100000000) reached.',
    f'{ts(2700)} 10 WARNING ? odoo.service.server: Gevent virtual memory limit reached: 1200000000',
    f'{ts(2600)} 100 ERROR ? odoo.service.server: WorkerHTTP (12) timeout after 2700s',
    f'{ts(2500)} 7 ERROR db odoo.http: Exception during request handling.',
    'Traceback (most recent call last):',
    '  File "/opt/odoo/odoo/http.py", line 1, in dispatch',
    'MemoryError',
    f'{ts(2400)} 7 INFO db odoo.service.server: Worker (7) max request (8196) reached.',
    f'{ts(2300)} 7 ERROR db odoo.service.server: Worker (7) CPU time limit (2100) reached.',
    f'{ts(2200)} 8 INFO db werkzeug: 1.2.3.4 - - "GET /web/assets HTTP/1.1" 200 - 1 0.01 0.02',
    f'{ts(100)} 7 INFO db werkzeug: 1.2.3.4 - - "GET /web HTTP/1.1" 200 - 1 0.01 0.02',
]
open(log, 'w').write('\n'.join(L) + '\n')
PY

SINCE=$(python3 -c "from datetime import datetime,timezone; print(datetime.fromtimestamp($NOW-3000, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'))")

section "prefork: roles, memory, requests"
OUT=$("$SCRIPT" --json --since "$SINCE")
rc=$?
check_eq "exit code 0" "0" "$rc"
check_eq "schema" "1" "$(jget "$OUT" "d['schema']")"
check_eq "status ok" "ok" "$(jget "$OUT" "d['status']")"
check_eq "mode prefork" "prefork" "$(jget "$OUT" "d['mode']")"
check_eq "roles in order" "master,gevent,http,unknown_worker,cron" \
  "$(jget "$OUT" "','.join(p['role'] for p in d['processes'])")"
check_eq "grandchild and non-odoo child ignored" "5" "$(jget "$OUT" "len(d['processes'])")"
check_eq "http 7 pct_soft" "90.6" "$(jget "$OUT" "[p for p in d['processes'] if p['container_pid']==7][0]['pct_soft']")"
check_eq "http 7 rlimit_as" "2684354560" "$(jget "$OUT" "[p for p in d['processes'] if p['container_pid']==7][0]['rlimit_as']")"
check_eq "http 7 requests (pid reuse before start excluded)" "3" \
  "$(jget "$OUT" "[p for p in d['processes'] if p['container_pid']==7][0]['request_count']")"
check_eq "http 7 not partial" "False" "$(jget "$OUT" "[p for p in d['processes'] if p['container_pid']==7][0]['count_partial']")"
check_eq "worker 8 requests" "2" "$(jget "$OUT" "[p for p in d['processes'] if p['container_pid']==8][0]['request_count']")"
check_eq "worker 8 partial (older than log)" "True" \
  "$(jget "$OUT" "[p for p in d['processes'] if p['container_pid']==8][0]['count_partial']")"
check_eq "cron requests null" "None" "$(jget "$OUT" "[p for p in d['processes'] if p['role']=='cron'][0]['request_count']")"
check_eq "master pct_soft null" "None" "$(jget "$OUT" "d['processes'][0]['pct_soft']")"
check_eq "gevent vms_mb" "683.6" "$(jget "$OUT" "d['summary']['gevent_vms_mb']")"
check_eq "expected http workers" "2" "$(jget "$OUT" "d['summary']['expected_http_workers']")"
check_eq "max pct_soft" "90.6" "$(jget "$OUT" "d['summary']['max_pct_soft']")"
check_eq "malloc arena" "2" "$(jget "$OUT" "d['malloc_arena_max']")"

section "events since --since"
for kv in soft_limit:1 gevent_soft_limit:1 hard_limit:1 max_request:1 cpu_timeout:1 real_timeout:1; do
  check_eq "event ${kv%%:*}" "${kv##*:}" "$(jget "$OUT" "d['events']['${kv%%:*}']['count']")"
done
check_eq "event sample pid" "8" "$(jget "$OUT" "d['events']['soft_limit']['samples'][0]['pid']")"
check_eq "events not partial" "False" "$(jget "$OUT" "d['events_partial']")"

section "config drift"
check_eq "LIMIT_REQUEST drift" "{'running': 8196, 'env': 10000}" "$(jget "$OUT" "d['config_drift']['LIMIT_REQUEST']")"
check_eq "only one drift" "1" "$(jget "$OUT" "len(d['config_drift'])")"

section "default window (24h) reaches before the log: events partial"
OUT2=$("$SCRIPT" --json)
check_eq "soft_limit counts both" "2" "$(jget "$OUT2" "d['events']['soft_limit']['count']")"
check_eq "events partial" "True" "$(jget "$OUT2" "d['events_partial']")"

section "table output"
TABLE=$("$SCRIPT" --since "$SINCE")
case "$TABLE" in *"status: ok"*"unknown_worker"*"LIMIT_REQUEST: running=8196 .env=10000"*) pass "table renders";; *) fail "table renders: $TABLE";; esac

section "scan budget"
OUT3=$(WORKER_MONITOR_MAX_SCAN_MB=0.001 "$SCRIPT" --json --since "$SINCE")
check_eq "budget hit" "True" "$(jget "$OUT3" "d['log']['budget_hit']")"

section "status cases"
OUT4=$(WORKER_MONITOR_MASTER_PID=999 "$SCRIPT" --json)
check_eq "container_down" "container_down" "$(jget "$OUT4" "d['status']")"
check_eq "container_down events still read" "2" "$(jget "$OUT4" "d['events']['soft_limit']['count']")"

mv "$LOG" "$LOG.bak"
OUT5=$("$SCRIPT" --json)
check_eq "log_unreadable" "log_unreadable" "$(jget "$OUT5" "d['status']")"
check_eq "log_unreadable keeps memory" "90.6" "$(jget "$OUT5" "d['summary']['max_pct_soft']")"
check_eq "log_unreadable events null" "None" "$(jget "$OUT5" "d['events']['soft_limit']['count']")"
mv "$LOG.bak" "$LOG"

python3 - "$PROC" <<'PY'
import sys
p = sys.argv[1] + '/100/cmdline'
argv = open(p, 'rb').read().split(b'\0')
argv = [a.replace(b'--workers=2', b'--workers=0') for a in argv]
open(p, 'wb').write(b'\0'.join(argv))
PY
OUT6=$("$SCRIPT" --json)
check_eq "threaded_mode" "threaded_mode" "$(jget "$OUT6" "d['status']")"
check_eq "threaded limits not enforced" "False" "$(jget "$OUT6" "d['limits_enforced']")"

python3 - "$PROC" <<'PY'
import sys
p = sys.argv[1] + '/100/cmdline'
argv = open(p, 'rb').read().split(b'\0')
open(p, 'wb').write(b'\0'.join([b'python', b'/tmp/debugpy', b'--listen', b'0.0.0.0:5678'] + argv[1:]))
PY
OUT7=$("$SCRIPT" --json)
check_eq "debug_mode" "debug_mode" "$(jget "$OUT7" "d['status']")"

section "bus_bus messages by type"
check_eq "no DB name: error, report still written" "database name unknown: DB_NAME is not set in .env" "$(jget "$OUT7" "d['bus']['error']")"
OUT8=$(WORKER_MONITOR_DB=000-my_db "$SCRIPT" --json)
check_eq "missing lib is an error" "True" "$(jget "$OUT8" "d['bus']['error'].endswith('odoo_sizes.sh not found')")"
mkdir -p "$DEP/scripts/lib"
cat > "$DEP/scripts/lib/odoo_sizes.sh" <<'LIB'
odoo_sizes_psql() {
  printf '%s\n' "$@" > "$(dirname "$1")/psql_args"
  [ -z "${FAKE_PSQL_FAIL:-}" ] || { echo "could not change directory" >&2; echo 'ERROR:  relation "bus_bus" does not exist' >&2; return 1; }
  echo '{"rows":[{"type":"big","count":2,"bytes":20480,"size":"20 kB"},{"type":"small","count":1,"bytes":10,"size":"10 bytes"}],"total":{"count":3,"bytes":20490,"size":"20 kB"},"largest_channel":{"count":1,"bytes":10240,"size":"10 kB"}}'
}
LIB
OUT8=$(WORKER_MONITOR_DB=000-my_db "$SCRIPT" --json)
check_eq "bus rows" "[('big', 2, '20 kB'), ('small', 1, '10 bytes')]" "$(jget "$OUT8" "[(b['type'], b['count'], b['size']) for b in d['bus']['rows']]")"
check_eq "bus database from WORKER_MONITOR_DB" "000-my_db None" "$(jget "$OUT8" "str(d['bus']['database']) + ' ' + str(d['bus']['error'])")"
check_eq "query is time limited and read-only" "2" "$(grep -cE "statement_timeout = '15s'|default_transaction_read_only = on" "$DEP/psql_args")"
check_eq "bus total and largest channel" "3 20490 10240" "$(jget "$OUT8" "f\"{d['bus']['total']['count']} {d['bus']['total']['bytes']} {d['bus']['largest_channel']['bytes']}\"")"
check_eq "table shows bus rows, total, largest channel" "3" "$(WORKER_MONITOR_DB=000-my_db "$SCRIPT" | grep -cE '(big +2 +20 kB)|(total +3 +20 kB)|(one user\) +1 +10 kB)')"
OUT8=$(FAKE_PSQL_FAIL=1 WORKER_MONITOR_DB=000-my_db "$SCRIPT" --json)
check_eq "SQL error reported" 'ERROR:  relation "bus_bus" does not exist' "$(jget "$OUT8" "d['bus']['error']")"
rm -f "$DEP/psql_args"
OUT8=$(WORKER_MONITOR_DB='host=evil dbname=x' "$SCRIPT" --json)
check_eq "connection string refused" "invalid database name" "$(jget "$OUT8" "d['bus']['error']")"
check_eq "connection string never reaches psql" "no" "$([ -e "$DEP/psql_args" ] && echo yes || echo no)"
echo 'DB_NAME=from_env' >> "$DEP/.env"
check_eq "DB_NAME from .env as fallback" "from_env" "$(jget "$("$SCRIPT" --json)" "d['bus']['database']")"

section "argument and environment errors"
"$SCRIPT" --since not-a-date >/dev/null 2>&1; check_eq "bad --since exits 2" "2" "$?"
"$SCRIPT" --json --watch 5 >/dev/null 2>&1; check_eq "--json with --watch exits 2" "2" "$?"
mv "$DEP/.env" "$DEP/.env.bak"
"$SCRIPT" --json >/dev/null 2>&1; check_eq ".env missing exits 4" "4" "$?"
mv "$DEP/.env.bak" "$DEP/.env"

echo
echo "Passed: $passed  Failed: $failed"
[ "$failed" -eq 0 ]
