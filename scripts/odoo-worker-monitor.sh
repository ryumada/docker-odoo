#!/usr/bin/env bash
set -euo pipefail
# Category: Monitoring
# Description: Odoo worker memory monitor: per-process VMS/RSS against limit_memory_soft/hard, requests per worker against limit_request, limit/timeout events from the Odoo log, and what fills bus_bus.
# Usage: sudo ./scripts/odoo-worker-monitor.sh [--json] [--since ISO8601] [--watch SECONDS]
# Dependencies: python3, docker, scripts/lib/odoo_sizes.sh (PostgreSQL access for the bus_bus query)
#
# Read-only and stateless. Processes are read from the host's /proc (the container's PID 1 comes from
# `docker inspect`), so nothing runs inside the container. Requests and events come from the active
# Odoo log file, read from its end back to the start of the oldest worker (or --since, if older).
# Odoo forces TZ=UTC at startup, so log timestamps are UTC.
#
# "bus" lists the stored bus.bus messages by type. Gevent loads the messages a browser missed when it
# reconnects, so a large bus_bus can push gevent over its memory limit. The database is WORKER_MONITOR_DB
# (set by Deployment Control), else DB_NAME in .env. A failed query only sets bus.error; --watch skips it.
#
# Output: a table (default), or JSON with --json (schema 1) for SudoDevOps Deployment Control.
# Exit codes: 0 = report written (check "status": ok | container_down | threaded_mode | debug_mode |
# log_unreadable), 2 = bad arguments, 4 = .env missing. Not root: re-runs itself with sudo.
#
# Test-only overrides: WORKER_MONITOR_PROC_ROOT (a fake /proc), WORKER_MONITOR_MASTER_PID (skips
# docker inspect), WORKER_MONITOR_NOW (epoch seconds), WORKER_MONITOR_MAX_SCAN_MB (default 512).

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
DEPLOYMENT_DIR=$(cd "$SCRIPT_DIR/.." && pwd -P)

if [ "$(id -u)" -ne 0 ] && [ -z "${WORKER_MONITOR_PROC_ROOT:-}" ]; then
  exec sudo -- "$0" "$@"
fi

exec python3 - "$DEPLOYMENT_DIR" "$@" <<'PY'
import argparse
import configparser
import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime, timedelta, timezone

SCHEMA_VERSION = 1
PROC = os.environ.get('WORKER_MONITOR_PROC_ROOT') or '/proc'
MAX_SCAN_BYTES = int(float(os.environ.get('WORKER_MONITOR_MAX_SCAN_MB') or 512) * 1024 * 1024)
SAMPLES_PER_EVENT = 5

# octet_length() reads the size from the row header and left() only the start of the message: the same
# result as length(message) and message::json->>'type' (Odoo writes ASCII JSON, "type" first), without
# unpacking every message, which takes too long on a bus_bus of several GB.
BUS_SQL = """
WITH grouped AS (
  SELECT channel, type, count(*) AS count, coalesce(sum(bytes), 0)::bigint AS bytes
  FROM (SELECT channel, coalesce(substring(left(message, 200) from '"type": ?"([^"]*)"'), '(unknown)') AS type,
               octet_length(message) AS bytes FROM bus_bus) m
  GROUP BY channel, type
), types AS (
  SELECT type, sum(count)::bigint AS count, sum(bytes)::bigint AS bytes,
         pg_size_pretty(sum(bytes)::bigint) AS size FROM grouped GROUP BY type
), channels AS (
  SELECT sum(count)::bigint AS count, sum(bytes)::bigint AS bytes,
         pg_size_pretty(sum(bytes)::bigint) AS size FROM grouped GROUP BY channel
)
SELECT json_build_object(
  'rows', (SELECT coalesce(json_agg(t ORDER BY t.bytes DESC, t.type), '[]') FROM types t),
  'total', (SELECT json_build_object('count', coalesce(sum(count), 0)::bigint, 'bytes', coalesce(sum(bytes), 0)::bigint,
                                     'size', pg_size_pretty(coalesce(sum(bytes), 0)::bigint)) FROM types),
  'largest_channel', (SELECT row_to_json(c) FROM channels c ORDER BY c.bytes DESC LIMIT 1))
"""
# Not a connection string: psql -d also accepts "host=..." and "postgresql://..."
DB_NAME_RE = re.compile(r'[A-Za-z0-9_][A-Za-z0-9_.-]*')

LOG_LINE_RE = re.compile(
    r'^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}),\d{3}\s+(\d+)\s+(DEBUG|INFO|WARNING|ERROR|CRITICAL)\s+(\S+)\s+([^:]+):\s*(.*)$'
)
ALIVE_RE = re.compile(r'\bWorker (Worker\w+) \((\d+)\) alive')
ROLE_BY_CLASS = {'WorkerHTTP': 'http', 'WorkerCron': 'cron'}

# Order matters: the gevent message also contains "virtual memory limit".
EVENT_RULES = [
    ('gevent_soft_limit', re.compile(r'Gevent virtual memory limit')),
    ('soft_limit', re.compile(r'virtual memory limit')),
    ('max_request', re.compile(r'max request \(.*\) reached')),
    ('cpu_timeout', re.compile(r'CPU time limit')),
    ('real_timeout', re.compile(r'\btimeout after \d+s')),
]
EVENT_KEYS = ['soft_limit', 'gevent_soft_limit', 'hard_limit', 'max_request', 'cpu_timeout', 'real_timeout']

LIMIT_KEYS = [
    'workers', 'max_cron_threads', 'limit_memory_soft', 'limit_memory_hard',
    'limit_memory_soft_gevent', 'limit_memory_hard_gevent', 'limit_time_cpu',
    'limit_time_real', 'limit_time_real_cron', 'limit_request',
]
# .env key -> (limit key, value entrypoint.sh uses when the .env value is empty)
ENV_DEFAULTS = {
    'WORKERS': ('workers', 4),
    'MAX_CRON_THREADS': ('max_cron_threads', 2),
    'LIMIT_MEMORY_SOFT': ('limit_memory_soft', 1073741824),
    'LIMIT_MEMORY_HARD': ('limit_memory_hard', 2684354560),
    'LIMIT_TIME_CPU': ('limit_time_cpu', 2100),
    'LIMIT_TIME_REAL': ('limit_time_real', 2700),
    'LIMIT_TIME_REAL_CRON': ('limit_time_real_cron', 3600),
    'LIMIT_REQUEST': ('limit_request', 8196),
}
MALLOC_COMPOSE_DEFAULT = '2'  # docker-compose.yml: MALLOC_ARENA_MAX=${MALLOC_ARENA_MAX:-2}


# ---------- .env / config ----------

def clean_env_val(v):
    v = re.sub(r'\s*#.*', '', v).strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in ('"', "'"):
        v = v[1:-1]
    return v


def load_env(dep_dir):
    env = {}
    with open(os.path.join(dep_dir, '.env'), 'r', errors='replace') as f:
        for line in f:
            line = line.rstrip('\n')
            if not line or line.lstrip().startswith('#') or '=' not in line:
                continue
            k, v = line.split('=', 1)
            env[k.strip()] = clean_env_val(v)
    return env


def to_int(v):
    try:
        return int(float(str(v).strip()))
    except (TypeError, ValueError):
        return None


def parse_cmdline_args(argv):
    """--key=value / --key value -> {key_with_underscores: value}."""
    out = {}
    i = 0
    while i < len(argv):
        a = argv[i]
        if a.startswith('--'):
            body = a[2:]
            if '=' in body:
                k, v = body.split('=', 1)
            elif i + 1 < len(argv) and not argv[i + 1].startswith('-'):
                k, v = body, argv[i + 1]
                i += 1
            else:
                k, v = body, ''
            out[k.replace('-', '_')] = v
        elif a == '-c' and i + 1 < len(argv):
            out['config'] = argv[i + 1]
            i += 1
        i += 1
    return out


def load_odoo_conf(dep_dir):
    path = os.path.join(dep_dir, 'conf', 'odoo.conf')
    cp = configparser.RawConfigParser()
    try:
        cp.read(path)
        return dict(cp.items('options')) if cp.has_section('options') else {}
    except (configparser.Error, OSError):
        return {}


def resolve_limits(cmd_args, odoo_conf):
    limits, sources = {}, {}
    for key in LIMIT_KEYS:
        if key in cmd_args and to_int(cmd_args[key]) is not None:
            limits[key], sources[key] = to_int(cmd_args[key]), 'cmdline'
        elif key in odoo_conf and to_int(odoo_conf[key]) is not None:
            limits[key], sources[key] = to_int(odoo_conf[key]), 'odoo_conf'
        else:
            limits[key], sources[key] = None, None
    return limits, sources


# ---------- /proc ----------

def read_text(path, binary=False):
    try:
        with open(path, 'rb' if binary else 'r') as f:
            return f.read()
    except OSError:
        return None


def read_cmdline(pid):
    raw = read_text(f'{PROC}/{pid}/cmdline', binary=True)
    return [p.decode('utf-8', 'replace') for p in raw.split(b'\0') if p] if raw else []


def read_environ(pid):
    raw = read_text(f'{PROC}/{pid}/environ', binary=True)
    if raw is None:
        return None
    env = {}
    for part in raw.split(b'\0'):
        if b'=' in part:
            k, v = part.split(b'=', 1)
            env[k.decode('utf-8', 'replace')] = v.decode('utf-8', 'replace')
    return env


def read_stat(pid):
    """-> (ppid, starttime_ticks) or None. comm may contain spaces/parens: split after the last ')'."""
    raw = read_text(f'{PROC}/{pid}/stat')
    if not raw or ')' not in raw:
        return None
    fields = raw.rsplit(')', 1)[1].split()
    # fields[0] is field 3 (state); ppid = field 4, starttime = field 22
    try:
        return int(fields[1]), int(fields[19])
    except (IndexError, ValueError):
        return None


def read_status(pid):
    raw = read_text(f'{PROC}/{pid}/status') or ''
    out = {}
    for line in raw.splitlines():
        if ':' not in line:
            continue
        k, v = line.split(':', 1)
        out[k.strip()] = v.strip()
    return out


def kb_field_bytes(status, key):
    v = status.get(key)
    if not v:
        return None
    n = to_int(v.split()[0])
    return n * 1024 if n is not None else None


def read_rlimit_as(pid):
    raw = read_text(f'{PROC}/{pid}/limits') or ''
    for line in raw.splitlines():
        if line.startswith('Max address space'):
            parts = line[len('Max address space'):].split()
            if parts:
                return None if parts[0] == 'unlimited' else to_int(parts[0])
    return None


def boot_time():
    raw = read_text(f'{PROC}/stat') or ''
    for line in raw.splitlines():
        if line.startswith('btime '):
            return int(line.split()[1])
    return None


def children_of(ppid):
    kids = []
    try:
        names = os.listdir(PROC)
    except OSError:
        return kids
    for name in names:
        if not name.isdigit():
            continue
        st = read_stat(name)
        if st and st[0] == ppid:
            kids.append(int(name))
    return sorted(kids)


def is_odoo(argv):
    return any('odoo-bin' in a or os.path.basename(a) == 'odoo' for a in argv)


def docker_master_pid(container):
    forced = os.environ.get('WORKER_MONITOR_MASTER_PID')
    if forced:
        return to_int(forced), None
    try:
        res = subprocess.run(
            ['docker', 'inspect', '-f', '{{.State.Pid}}', container],
            capture_output=True, text=True, timeout=15,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        return None, f'docker inspect failed: {exc}'
    if res.returncode != 0:
        return None, (res.stderr.strip() or f'docker inspect exited {res.returncode}')
    pid = to_int(res.stdout)
    return (pid if pid else None), (None if pid else 'container is not running')


def find_odoo_master(pid1):
    """PID 1 is Odoo itself (entrypoint execs it); with an init (tini/docker-init) look one level down."""
    if is_odoo(read_cmdline(pid1)):
        return pid1
    for kid in children_of(pid1):
        if is_odoo(read_cmdline(kid)):
            return kid
    return None


# ---------- log ----------

def reverse_lines(path, budget):
    """Yield (line, bytes_read_so_far) from the end of the file backward."""
    with open(path, 'rb') as f:
        f.seek(0, os.SEEK_END)
        pos = f.tell()
        tail = b''
        read_total = 0
        while pos > 0 and read_total < budget:
            step = min(65536, pos, budget - read_total)
            pos -= step
            f.seek(pos)
            chunk = f.read(step) + tail
            read_total += step
            lines = chunk.split(b'\n')
            tail = lines.pop(0)
            for raw in reversed(lines):
                yield raw.decode('utf-8', 'replace'), read_total
        # A leftover cut by the budget is a partial line: only the file's first line is yielded.
        if tail and pos == 0:
            yield tail.decode('utf-8', 'replace'), read_total


def parse_ts(s):
    return datetime.strptime(s, '%Y-%m-%d %H:%M:%S').replace(tzinfo=timezone.utc).timestamp()


def scan_log(path, since_epoch, workers_by_cpid):
    """workers_by_cpid: container pid -> start epoch. Returns dict with roles, counts, events, coverage."""
    result = {
        'roles': {}, 'requests': {cpid: 0 for cpid in workers_by_cpid},
        'events': {k: {'count': 0, 'samples': []} for k in EVENT_KEYS},
        'earliest_ts': None, 'reached_start': False, 'budget_hit': False, 'bytes_scanned': 0,
    }
    starts = list(workers_by_cpid.values())
    cutoff = min([since_epoch] + starts) if starts else since_epoch
    pending = []

    def handle(ts, pid, logger, msg, cont):
        start = workers_by_cpid.get(pid)
        if start is not None and ts >= start - 2:
            if logger == 'werkzeug':
                result['requests'][pid] += 1
            m = ALIVE_RE.search(msg)
            if m and int(m.group(2)) == pid:
                result['roles'].setdefault(pid, ROLE_BY_CLASS.get(m.group(1), 'unknown_worker'))
        if ts < since_epoch:
            return
        key = None
        for k, rx in EVENT_RULES:
            if rx.search(msg):
                key = k
                break
        if key is None and ('MemoryError' in msg or any('MemoryError' in c for c in cont)):
            key = 'hard_limit'
        if key:
            ev = result['events'][key]
            ev['count'] += 1
            if len(ev['samples']) < SAMPLES_PER_EVENT:
                ev['samples'].append({
                    'ts': datetime.fromtimestamp(ts, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
                    'pid': pid, 'message': msg[:300],
                })

    finished_by_cutoff = False
    last_read = 0
    for line, read_total in reverse_lines(path, MAX_SCAN_BYTES):
        last_read = read_total
        m = LOG_LINE_RE.match(line)
        if not m:
            pending.append(line)
            continue
        ts = parse_ts(m.group(1))
        if ts < cutoff:
            finished_by_cutoff = True
            break
        pending.reverse()
        handle(ts, int(m.group(2)), m.group(5).strip(), m.group(6), pending)
        pending = []
        result['earliest_ts'] = ts
    result['bytes_scanned'] = last_read
    if not finished_by_cutoff:
        size = os.path.getsize(path)
        if last_read >= MAX_SCAN_BYTES and size > MAX_SCAN_BYTES:
            result['budget_hit'] = True
        else:
            result['reached_start'] = True
    return result


def resolve_log_path(dep_dir, env, cmd_args):
    candidates = []
    if cmd_args.get('logfile'):
        candidates.append(cmd_args['logfile'])
    svc = env.get('SERVICE_NAME') or os.path.basename(dep_dir.rstrip('/'))
    active_dep = env.get('ACTIVE_DEPLOYMENT', '')
    active_svc = f'{svc}-{active_dep}' if active_dep else svc
    log_dir = env.get('ODOO_LOG_DIR_SERVICE') or f'/var/log/odoo/{svc}'
    candidates.append(os.path.join(log_dir, f'{active_svc}.log'))
    for c in candidates:
        if os.path.isfile(c):
            return c
    return candidates[0] if candidates else None


# ---------- report ----------

def mib(b):
    return round(b / 1048576.0, 1) if b is not None else None


def pct(a, b):
    return round(a * 100.0 / b, 1) if a is not None and b else None


def iso(epoch):
    return datetime.fromtimestamp(epoch, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def parse_since(s, now):
    if not s:
        return now - 86400
    s = s.strip().replace('Z', '+00:00')
    if ' ' in s and 'T' not in s:
        s = s.replace(' ', 'T', 1)
    dt = datetime.fromisoformat(s)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.timestamp()


def read_bus(dep_dir, env):
    """Stored bus.bus messages: by type (largest first), their total, and the largest channel, which is
    roughly the most one user's browser has to catch up on. Never raises: a failure is returned in 'error'."""
    db = (os.environ.get('WORKER_MONITOR_DB') or env.get('DB_NAME') or '').strip()
    bus = {'database': db or None, 'rows': [], 'total': None, 'largest_channel': None, 'error': None}
    if not db:
        bus['error'] = 'database name unknown: DB_NAME is not set in .env'
        return bus
    if not DB_NAME_RE.fullmatch(db):
        bus['error'] = 'invalid database name'
        return bus
    lib = os.path.join(dep_dir, 'scripts', 'lib', 'odoo_sizes.sh')
    if not os.path.isfile(lib):
        bus['error'] = f'{lib} not found'
        return bus
    # `timeout` stops the whole process group; subprocess's own timeout would leave psql holding the pipe.
    cmd = ['timeout', '-k', '5', '30', 'bash', '-c', 'source "$1" && shift && odoo_sizes_psql "$@"', 'bus', lib,
           os.path.join(dep_dir, '.env'), '-X', '-q', '-tA', '-v', 'ON_ERROR_STOP=1', '-d', db,
           '-c', "SET statement_timeout = '15s'", '-c', 'SET default_transaction_read_only = on', '-c', BUS_SQL]
    try:
        res = subprocess.run(cmd, capture_output=True, text=True, stdin=subprocess.DEVNULL, cwd='/')
    except OSError as exc:
        bus['error'] = f'psql failed: {exc}'
        return bus
    if res.returncode == 124:
        bus['error'] = 'query timed out'
    elif res.returncode != 0:
        lines = [ln for ln in res.stderr.splitlines() if ln.strip()]
        found = [ln for ln in lines if 'ERROR' in ln or 'FATAL' in ln] or lines[-1:]
        bus['error'] = found[0].strip()[:300] if found else f'psql exited {res.returncode}'
    else:
        try:
            bus.update(json.loads(res.stdout))
        except ValueError:
            bus['error'] = 'unexpected psql output'
    return bus


def build_report(dep_dir, since_arg, with_bus=True):
    now = float(os.environ.get('WORKER_MONITOR_NOW') or time.time())
    env = load_env(dep_dir)
    since = parse_since(since_arg, now)
    service = env.get('SERVICE_NAME') or os.path.basename(dep_dir.rstrip('/'))
    container = env.get('ACTIVE_SERVICE_NAME') or service
    warnings = []

    report = {
        'schema': SCHEMA_VERSION, 'status': 'ok', 'generated_at': iso(now), 'since': iso(since),
        'service': service, 'container': container, 'mode': None, 'limits_enforced': None,
        'limits': {k: None for k in LIMIT_KEYS}, 'limits_source': {k: None for k in LIMIT_KEYS},
        'malloc_arena_max': None, 'config_drift': {}, 'summary': {}, 'processes': [],
        'events': {k: {'count': 0, 'samples': []} for k in EVENT_KEYS}, 'events_partial': False,
        'log': {'path': None, 'readable': False, 'bytes_scanned': 0, 'earliest_ts': None, 'budget_hit': False},
        'bus': read_bus(dep_dir, env) if with_bus else None,
        'warnings': warnings,
    }

    pid1, err = docker_master_pid(container)
    master = find_odoo_master(pid1) if pid1 else None
    if pid1 and not master:
        err = f'no Odoo process found under container PID {pid1}'
    if not master:
        report['status'] = 'container_down'
        if err:
            warnings.append(err)

    cmd_args = {}
    procs = []
    if master:
        master_argv = read_cmdline(master)
        cmd_args = parse_cmdline_args(master_argv)
        limits, sources = resolve_limits(cmd_args, load_odoo_conf(dep_dir))
        report['limits'], report['limits_source'] = limits, sources

        debug = any('debugpy' in a for a in master_argv)
        workers = limits['workers'] or 0
        report['mode'] = 'debug' if debug else ('threaded' if workers == 0 else 'prefork')
        report['limits_enforced'] = report['mode'] == 'prefork'
        if debug:
            report['status'] = 'debug_mode'
        elif workers == 0:
            report['status'] = 'threaded_mode'

        environ = read_environ(master)
        if environ is None:
            warnings.append('cannot read master environ (not root?): MALLOC_ARENA_MAX unknown')
        else:
            report['malloc_arena_max'] = environ.get('MALLOC_ARENA_MAX')

        # Drift: what the running master uses vs what .env (or entrypoint's default) would give on restart.
        for env_key, (lim_key, default) in ENV_DEFAULTS.items():
            if sources.get(lim_key) != 'cmdline':
                continue
            raw = env.get(env_key, '')
            expected = to_int(raw) if raw else default
            if expected is not None and expected != limits[lim_key]:
                report['config_drift'][env_key] = {'running': limits[lim_key], 'env': expected}
        if environ is not None:
            expected_malloc = env.get('MALLOC_ARENA_MAX') or MALLOC_COMPOSE_DEFAULT
            running_malloc = environ.get('MALLOC_ARENA_MAX')
            if running_malloc != expected_malloc:
                report['config_drift']['MALLOC_ARENA_MAX'] = {'running': running_malloc, 'env': expected_malloc}

        btime = boot_time()
        clk = os.sysconf('SC_CLK_TCK')

        def proc_info(pid, role):
            st = read_stat(pid)
            status = read_status(pid)
            nspid = status.get('NSpid', '').split()
            start = (btime + st[1] / clk) if (st and btime is not None) else None
            return {
                'role': role, 'pid': pid, 'container_pid': to_int(nspid[-1]) if nspid else pid,
                'start_epoch': start, 'age_s': int(now - start) if start else None,
                'vms': kb_field_bytes(status, 'VmSize'), 'rss': kb_field_bytes(status, 'VmRSS'),
                'rlimit_as': read_rlimit_as(pid),
            }

        procs.append(proc_info(master, 'master'))
        for kid in children_of(master):
            argv = read_cmdline(kid)
            if 'gevent' in argv:
                procs.append(proc_info(kid, 'gevent'))
            elif argv == master_argv:  # forked workers keep the master's cmdline
                procs.append(proc_info(kid, 'worker'))

    # ----- log -----
    log_path = resolve_log_path(dep_dir, env, cmd_args)
    report['log']['path'] = log_path
    workers_by_cpid = {p['container_pid']: p['start_epoch'] for p in procs
                       if p['role'] == 'worker' and p['start_epoch'] is not None}
    scan = None
    if log_path and os.access(log_path, os.R_OK) and os.path.isfile(log_path):
        try:
            scan = scan_log(log_path, since, workers_by_cpid)
        except OSError as exc:
            warnings.append(f'cannot read log: {exc}')
    if scan is None:
        if report['status'] == 'ok':
            report['status'] = 'log_unreadable'
        warnings.append(f'Odoo log not readable: {log_path}')
        report['events'] = {k: {'count': None, 'samples': []} for k in EVENT_KEYS}
    else:
        report['log'].update({
            'readable': True, 'bytes_scanned': scan['bytes_scanned'], 'budget_hit': scan['budget_hit'],
            'earliest_ts': iso(scan['earliest_ts']) if scan['earliest_ts'] else None,
        })
        report['events'] = scan['events']
        incomplete = scan['reached_start'] or scan['budget_hit']
        earliest = scan['earliest_ts'] if scan['earliest_ts'] is not None else now
        report['events_partial'] = incomplete and since < earliest
        if scan['budget_hit']:
            warnings.append(f'log scan stopped at {MAX_SCAN_BYTES // 1048576} MiB: older data not counted')

    # ----- per-process rows -----
    lim = report['limits']
    rows = []
    for p in procs:
        role = p['role']
        cpid = p['container_pid']
        if role == 'worker':
            role = (scan['roles'].get(cpid) if scan else None) or 'unknown_worker'
        if role == 'gevent':
            soft = lim['limit_memory_soft_gevent'] or lim['limit_memory_soft']
            hard = lim['limit_memory_hard_gevent'] or lim['limit_memory_hard']
        else:
            soft, hard = lim['limit_memory_soft'], lim['limit_memory_hard']
        enforced = report['limits_enforced'] and role != 'master'

        req = None
        partial = False
        if scan and role in ('http', 'unknown_worker'):
            req = scan['requests'].get(cpid, 0)
            incomplete = scan['reached_start'] or scan['budget_hit']
            earliest = scan['earliest_ts'] if scan['earliest_ts'] is not None else now
            partial = bool(incomplete and p['start_epoch'] is not None and p['start_epoch'] < earliest)
        rows.append({
            'role': role, 'pid': p['pid'], 'container_pid': cpid, 'age_s': p['age_s'],
            'vms_mb': mib(p['vms']), 'rss_mb': mib(p['rss']),
            'pct_soft': pct(p['vms'], soft) if enforced else None,
            'pct_hard': pct(p['vms'], hard) if enforced else None,
            'rlimit_as': p['rlimit_as'],
            'request_count': req,
            'pct_request': pct(req, lim['limit_request']) if (req is not None and enforced) else None,
            'count_partial': partial,
        })
    order = {'master': 0, 'gevent': 1, 'http': 2, 'unknown_worker': 3, 'cron': 4}
    rows.sort(key=lambda r: (order.get(r['role'], 9), r['pid']))
    report['processes'] = rows

    def count(role):
        return sum(1 for r in rows if r['role'] == role)

    gevent = next((r for r in rows if r['role'] == 'gevent'), None)
    soft_vals = [r['pct_soft'] for r in rows if r['pct_soft'] is not None]
    hard_vals = [r['pct_hard'] for r in rows if r['pct_hard'] is not None]
    report['summary'] = {
        'http_workers': count('http'), 'expected_http_workers': lim['workers'] if report['mode'] == 'prefork' else None,
        'cron_workers': count('cron'), 'expected_cron_workers': lim['max_cron_threads'] if report['mode'] == 'prefork' else None,
        'unknown_workers': count('unknown_worker'), 'gevent_present': gevent is not None,
        'gevent_vms_mb': gevent['vms_mb'] if gevent else None,
        'max_pct_soft': max(soft_vals) if soft_vals else None,
        'max_pct_hard': max(hard_vals) if hard_vals else None,
        'total_rss_mb': round(sum(r['rss_mb'] or 0 for r in rows), 1) if rows else None,
    }
    if count('unknown_worker'):
        warnings.append('some workers started before the log scan window: role unknown (http or cron)')
    return report


# ---------- table output ----------

def human_age(s):
    if s is None:
        return '-'
    d, rem = divmod(int(s), 86400)
    h, rem = divmod(rem, 3600)
    m = rem // 60
    if d:
        return f'{d}d{h:02d}h'
    if h:
        return f'{h}h{m:02d}m'
    return f'{m}m'


def render_table(r, color):
    def c(code, text):
        return f'\033[{code}m{text}\033[0m' if color else text

    def pct_cell(v, width):
        if v is None:
            return '-'.rjust(width)
        text = f'{v:.1f}'.rjust(width)
        if v >= 90:
            return c('0;31', text)
        if v >= 75:
            return c('0;33', text)
        return text

    def mib_limit(v):
        return f'{v // 1048576} MiB' if v else '-'

    lim = r['limits']
    out = []
    status_color = '0;32' if r['status'] == 'ok' else '0;33'
    out.append(c('1', f"Odoo worker monitor: {r['service']} (container {r['container']})")
               + f"   status: {c(status_color, r['status'])}   mode: {r['mode'] or '-'}   at {r['generated_at']}")
    out.append(f"Limits: soft {mib_limit(lim['limit_memory_soft'])} | hard {mib_limit(lim['limit_memory_hard'])}"
               f" | request {lim['limit_request'] or '-'} | cpu {lim['limit_time_cpu'] or '-'}s"
               f" | real {lim['limit_time_real'] or '-'}s | real_cron {lim['limit_time_real_cron'] or '-'}s"
               f" | MALLOC_ARENA_MAX={r['malloc_arena_max'] or '-'}")
    if lim['limit_memory_soft_gevent'] or lim['limit_memory_hard_gevent']:
        out.append(f"Gevent limits: soft {mib_limit(lim['limit_memory_soft_gevent'])}"
                   f" | hard {mib_limit(lim['limit_memory_hard_gevent'])}")
    s = r['summary']
    if s:
        out.append(f"Workers: http {s['http_workers']}/{s['expected_http_workers'] if s['expected_http_workers'] is not None else '-'}"
                   f" | cron {s['cron_workers']}/{s['expected_cron_workers'] if s['expected_cron_workers'] is not None else '-'}"
                   f"{' | unknown ' + str(s['unknown_workers']) if s['unknown_workers'] else ''}"
                   f" | gevent {'yes' if s['gevent_present'] else 'no'}"
                   f" | total RSS {s['total_rss_mb'] if s['total_rss_mb'] is not None else '-'} MiB")
    out.append('')
    if r['processes']:
        out.append(c('1', f"{'ROLE':<15}{'PID':>8}{'CTR':>6}{'AGE':>8}{'VMS MiB':>10}{'%SOFT':>7}{'%HARD':>7}"
                          f"{'RSS MiB':>10}{'REQUESTS':>11}{'%REQ':>7}"))
        for p in r['processes']:
            req = '-' if p['request_count'] is None else f"{'~' if p['count_partial'] else ''}{p['request_count']}"
            out.append(f"{p['role']:<15}{p['pid']:>8}{p['container_pid']:>6}{human_age(p['age_s']):>8}"
                       f"{(p['vms_mb'] if p['vms_mb'] is not None else '-'):>10}{pct_cell(p['pct_soft'], 7)}"
                       f"{pct_cell(p['pct_hard'], 7)}{(p['rss_mb'] if p['rss_mb'] is not None else '-'):>10}"
                       f"{req:>11}{pct_cell(p['pct_request'], 7)}")
        if any(p['count_partial'] for p in r['processes']):
            out.append('  ~ = worker older than the active log: count is a lower bound')
        out.append('')
    out.append(c('1', f"Events since {r['since']}" + (' (partial: older part is in rotated logs)' if r['events_partial'] else '')))
    ev = r['events']
    out.append('  ' + ' | '.join(f"{k} {ev[k]['count'] if ev[k]['count'] is not None else '-'}" for k in EVENT_KEYS))
    for k in EVENT_KEYS:
        for smp in ev[k]['samples'][:3]:
            out.append(f"  {k:<18}{smp['ts']}  pid {smp['pid']}  {smp['message'][:120]}")
    if r['bus']:
        out.append('')
        out.append(c('1', f"Bus messages stored in bus_bus ({r['bus']['database'] or '-'})"))
        if r['bus']['error']:
            out.append(c('0;33', f"  ! {r['bus']['error']}"))
        for b in r['bus']['rows']:
            out.append(f"  {b['type']:<40}{b['count']:>10}{b['size']:>12}")
        if r['bus']['total']:
            out.append(c('1', f"  {'total':<40}{r['bus']['total']['count']:>10}{r['bus']['total']['size']:>12}"))
        if r['bus']['largest_channel']:
            out.append(f"  {'largest single channel (one user)':<40}{r['bus']['largest_channel']['count']:>10}"
                       f"{r['bus']['largest_channel']['size']:>12}")
    if r['config_drift']:
        out.append('')
        out.append(c('0;33', 'Config drift (restart pending):'))
        for k, v in r['config_drift'].items():
            out.append(f"  {k}: running={v['running']} .env={v['env']}")
    if r['warnings']:
        out.append('')
        for w in r['warnings']:
            out.append(c('0;33', f'  ! {w}'))
    return '\n'.join(out)


def main():
    dep_dir = sys.argv[1]
    ap = argparse.ArgumentParser(prog='odoo-worker-monitor.sh',
                                 description='Odoo worker memory / request / limit-event monitor.')
    ap.add_argument('--json', action='store_true', help='print JSON (schema 1) instead of a table')
    ap.add_argument('--since', help='count log events from this time (ISO8601, UTC if no offset; default: 24h ago)')
    ap.add_argument('--watch', type=float, metavar='SECONDS', help='redraw the table every SECONDS (no JSON)')
    args = ap.parse_args(sys.argv[2:])
    if args.watch is not None and (args.json or args.watch <= 0):
        ap.error('--watch needs a positive interval and cannot be combined with --json')
    try:
        parse_since(args.since, time.time())
    except ValueError:
        ap.error(f'invalid --since: {args.since!r}')
    if not os.path.isfile(os.path.join(dep_dir, '.env')):
        print(f'.env not found in {dep_dir}', file=sys.stderr)
        sys.exit(4)

    if args.json:
        print(json.dumps(build_report(dep_dir, args.since), indent=None, separators=(',', ':')))
        return
    color = sys.stdout.isatty()
    if args.watch is None:
        print(render_table(build_report(dep_dir, args.since), color))
        return
    try:
        while True:
            text = render_table(build_report(dep_dir, args.since, with_bus=False), color)
            sys.stdout.write('\033[H\033[2J' + text + f'\n\n(refresh every {args.watch:g}s, Ctrl+C to quit)\n')
            sys.stdout.flush()
            time.sleep(args.watch)
    except KeyboardInterrupt:
        print()


main()
PY
