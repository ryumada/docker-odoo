#!/usr/bin/env bash
set -euo pipefail
# Category: Monitoring
# Description: Read-only log reader for SudoDevOps Deployment Control (live tail, rotated history,
#              streamed download, and incremental error scanning).
# Usage: sudo ./scripts/read-odoo-logs.sh <subcommand> [options]
# Dependencies: python3, xzcat (for .xz rotated logs), docker (for docker source/inspect)

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
DEPLOYMENT_DIR=$(cd "$SCRIPT_DIR/.." && pwd -P)

exec python3 - "$DEPLOYMENT_DIR" "$@" <<'PY'
import argparse
import base64
import hashlib
import json
import lzma
import os
import re
import subprocess
import sys
from datetime import datetime, timezone

SCHEMA_VERSION = 1
FILENAME_RE = re.compile(r'^[A-Za-z0-9._-]+$')
ODOO_LOG_LINE_RE = re.compile(
    r'^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2},\d{3})\s+(\d+)\s+(DEBUG|INFO|WARNING|ERROR|CRITICAL)\s+(\S+)\s+([^:]+):\s*(.*)$'
)
TIMESTAMP_LINE_RE = re.compile(
    r'^\[?\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:[.,]\d+)?(?:Z|[+-]\d{2}:?\d{2})?\]?(?:\s|$)'
)
DOCKER_TS_PREFIX_RE = re.compile(
    r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z\s+'
)
MAX_SNIPPET_CHARS = 65536
NORMALIZE_PATTERNS = [
    (re.compile(r'\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b', re.I), '<UUID>'),
    (re.compile(r'0x[0-9a-fA-F]+'), '<ADDR>'),
    (re.compile(r'\b\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:[.,]\d+)?Z?\b'), '<TS>'),
    (re.compile(r'\b\d+\b'), '<N>'),
]


def clean_env_val(v):
    v = re.sub(r'\s*#.*', '', v).strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in ('"', "'"):
        v = v[1:-1]
    return v


def load_env(dep_dir):
    env = {}
    env_path = os.path.join(dep_dir, '.env')
    try:
        with open(env_path, 'r', errors='replace') as f:
            for line in f:
                line = line.rstrip('\n')
                if not line or line.lstrip().startswith('#') or '=' not in line:
                    continue
                k, v = line.split('=', 1)
                env[k.strip()] = clean_env_val(v)
    except OSError:
        pass
    return env


def resolve_paths(dep_dir):
    env = load_env(dep_dir)
    svc = env.get('SERVICE_NAME') or os.path.basename(dep_dir.rstrip('/'))
    active_dep = env.get('ACTIVE_DEPLOYMENT', '')
    active_svc = f'{svc}-{active_dep}' if active_dep else svc
    container_name = env.get('ACTIVE_SERVICE_NAME') or svc
    log_dir = env.get('ODOO_LOG_DIR_SERVICE') or f'/var/log/odoo/{svc}'

    odoo_active = os.path.join(log_dir, f'{active_svc}.log')
    odoo_old = f'{odoo_active}-old'

    util_active = f'/var/log/odoo/_utilities/restart_{svc}.log'
    util_old = f'{util_active}-old'

    return {
        'service_name': svc,
        'active_service': active_svc,
        'container_name': container_name,
        'odoo': {'active': odoo_active, 'old_dir': odoo_old},
        'utility': {'active': util_active, 'old_dir': util_old},
    }


def safe_resolve_history_file(old_dir, filename):
    if not filename or not FILENAME_RE.match(filename):
        raise ValueError(f'Invalid filename: {filename!r}')
    real_old = os.path.realpath(old_dir)
    candidate = os.path.join(old_dir, filename)
    if os.path.islink(candidate):
        raise ValueError('Symlinks are not allowed')
    real_cand = os.path.realpath(candidate)
    if not real_cand.startswith(real_old + os.sep):
        raise ValueError('Path traversal rejected')
    if not os.path.isfile(real_cand):
        raise FileNotFoundError(f'File not found: {filename}')
    return real_cand


def open_log_lines(filepath):
    if filepath.endswith('.xz'):
        return lzma.open(filepath, 'rt', encoding='utf-8', errors='replace')
    return open(filepath, 'r', encoding='utf-8', errors='replace')


def is_log_entry_start(line, source='odoo'):
    if source == 'docker':
        line = DOCKER_TS_PREFIX_RE.sub('', line, count=1)
    return bool(TIMESTAMP_LINE_RE.match(line))


def line_matches_level(line, lvl, source='odoo'):
    if f' {lvl} ' in line or line.startswith(lvl):
        return True
    if source == 'docker':
        inner = DOCKER_TS_PREFIX_RE.sub('', line, count=1)
        if f' {lvl} ' in inner or inner.startswith(lvl):
            return True
    return False


def block_matches(block, level=None, query=None, source='odoo'):
    if not block:
        return False
    if level and level.upper() != 'ALL':
        lvl = level.upper()
        if is_log_entry_start(block[0], source=source):
            if not line_matches_level(block[0], lvl, source=source):
                return False
        else:
            if not any(line_matches_level(ln, lvl, source=source) for ln in block):
                return False
    if query:
        q = query.lower()
        if not any(q in ln.lower() for ln in block):
            return False
    return True


def filter_lines_by_block(lines, level=None, query=None, source='odoo'):
    has_level = bool(level and level.upper() != 'ALL')
    if not has_level and not query:
        return list(lines)

    out = []
    current_block = []
    for line in lines:
        if is_log_entry_start(line, source=source):
            if block_matches(current_block, level, query, source=source):
                out.extend(current_block)
            current_block = [line]
        else:
            current_block.append(line)
    if block_matches(current_block, level, query, source=source):
        out.extend(current_block)
    return out


def cmd_list(paths, args):
    if args.source == 'docker':
        return {
            'schema': SCHEMA_VERSION,
            'source': 'docker',
            'files': [{'filename': 'live', 'size_bytes': 0, 'compressed': False, 'mtime': None, 'is_active': True}],
        }
    src = paths[args.source]
    files = []
    active = src['active']
    if os.path.isfile(active) and not os.path.islink(active):
        st = os.stat(active)
        files.append({
            'filename': 'active',
            'display_name': os.path.basename(active),
            'size_bytes': st.st_size,
            'compressed': False,
            'mtime': datetime.fromtimestamp(st.st_mtime, tz=timezone.utc).isoformat(),
            'is_active': True,
        })
    old_dir = src['old_dir']
    if os.path.isdir(old_dir):
        entries = []
        for name in os.listdir(old_dir):
            if not FILENAME_RE.match(name):
                continue
            full = os.path.join(old_dir, name)
            if os.path.islink(full) or not os.path.isfile(full):
                continue
            st = os.stat(full)
            entries.append((st.st_mtime, {
                'filename': name,
                'display_name': name,
                'size_bytes': st.st_size,
                'compressed': name.endswith('.xz'),
                'mtime': datetime.fromtimestamp(st.st_mtime, tz=timezone.utc).isoformat(),
                'is_active': False,
            }))
        entries.sort(key=lambda x: x[0], reverse=True)
        files.extend(item for _, item in entries)
    return {'schema': SCHEMA_VERSION, 'source': args.source, 'files': files}


def cmd_tail(paths, args):
    if args.source == 'docker':
        cmd = ['docker', 'logs', '--timestamps']
        if args.since:
            cmd.extend(['--since', args.since])
        else:
            cmd.extend(['--tail', str(args.lines)])
        cmd.append(paths['container_name'])
        proc = subprocess.run(cmd, capture_output=True, text=True, errors='replace', timeout=15)
        raw = (proc.stdout or '') + (proc.stderr or '')
        lines = filter_lines_by_block(raw.splitlines(), args.level, args.query, source='docker')
        if len(lines) > args.lines:
            lines = lines[-args.lines:]
        return {
            'schema': SCHEMA_VERSION,
            'source': 'docker',
            'lines': lines,
            'inode': None,
            'offset': None,
            'rotated': False,
            'since': datetime.now(timezone.utc).isoformat(),
            'returncode': proc.returncode,
        }

    filepath = paths[args.source]['active']
    if not os.path.isfile(filepath):
        return {
            'schema': SCHEMA_VERSION,
            'source': args.source,
            'lines': [],
            'inode': None,
            'offset': 0,
            'rotated': False,
            'missing': True,
        }

    st = os.stat(filepath)
    cur_inode = st.st_ino
    cur_size = st.st_size
    rotated = False

    if args.inode is not None and args.offset is not None and args.inode == cur_inode and args.offset <= cur_size:
        start_pos = args.offset
        if cur_size - start_pos > args.max_bytes:
            start_pos = cur_size - args.max_bytes
        with open(filepath, 'rb') as f:
            f.seek(start_pos)
            data = f.read(args.max_bytes)
            new_offset = f.tell()
            raw_lines = data.decode('utf-8', errors='replace').splitlines()
            has_filter = bool((args.level and args.level.upper() != 'ALL') or args.query)
            if has_filter and start_pos > 0 and raw_lines and not is_log_entry_start(raw_lines[0], source=args.source):
                peek_start = max(0, start_pos - 32768)
                f.seek(peek_start)
                if peek_start > 0:
                    f.readline()
                peek_len = max(0, start_pos - f.tell())
                peek_lines = f.read(peek_len).decode('utf-8', errors='replace').splitlines()
                prev_block = []
                for pl in peek_lines:
                    if is_log_entry_start(pl, source=args.source):
                        prev_block = [pl]
                    elif prev_block:
                        prev_block.append(pl)
                first_ts_idx = next(
                    (i for i, ln in enumerate(raw_lines) if is_log_entry_start(ln, source=args.source)),
                    len(raw_lines),
                )
                leading = raw_lines[:first_ts_idx]
                rest = raw_lines[first_ts_idx:]
                lines = []
                if prev_block and block_matches(prev_block + leading, args.level, args.query, source=args.source):
                    lines.extend(leading)
                lines.extend(filter_lines_by_block(rest, args.level, args.query, source=args.source))
            else:
                lines = filter_lines_by_block(raw_lines, args.level, args.query, source=args.source)
        actual_start = start_pos
    else:
        rotated = args.inode is not None and (args.inode != cur_inode or (args.offset is not None and args.offset > cur_size))
        start_pos = max(0, cur_size - args.max_bytes)
        with open(filepath, 'rb') as f:
            f.seek(start_pos)
            if start_pos > 0:
                f.readline()  # align to next full line
            actual_start = f.tell()
            data = f.read(args.max_bytes)
            new_offset = f.tell()
        lines = filter_lines_by_block(
            data.decode('utf-8', errors='replace').splitlines(),
            args.level,
            args.query,
            source=args.source,
        )
        if len(lines) > args.lines:
            # Approximate start_offset if truncated to last N lines
            kept_bytes = sum(len(ln.encode('utf-8')) + 1 for ln in lines[-args.lines:])
            actual_start = max(actual_start, new_offset - kept_bytes)
            lines = lines[-args.lines:]

    return {
        'schema': SCHEMA_VERSION,
        'source': args.source,
        'lines': lines,
        'inode': cur_inode,
        'offset': new_offset,
        'start_offset': actual_start,
        'has_older': actual_start > 0,
        'size_bytes': cur_size,
        'rotated': rotated,
    }


def cmd_tail_before(paths, args):
    if args.source == 'docker':
        return {'schema': SCHEMA_VERSION, 'source': 'docker', 'lines': [], 'start_offset': 0, 'has_older': False}
    filepath = paths[args.source]['active']
    if not os.path.isfile(filepath):
        return {'schema': SCHEMA_VERSION, 'source': args.source, 'lines': [], 'start_offset': 0, 'has_older': False}

    before_offset = max(0, args.before_offset)
    if before_offset == 0:
        return {'schema': SCHEMA_VERSION, 'source': args.source, 'lines': [], 'start_offset': 0, 'has_older': False}

    start_pos = max(0, before_offset - args.max_bytes)
    with open(filepath, 'rb') as f:
        f.seek(start_pos)
        if start_pos > 0:
            f.readline()  # align to next full line
        actual_start = f.tell()
        to_read = max(0, before_offset - actual_start)
        data = f.read(to_read)

    lines = filter_lines_by_block(
        data.decode('utf-8', errors='replace').splitlines(),
        args.level,
        args.query,
        source=args.source,
    )
    if len(lines) > args.lines:
        kept_bytes = sum(len(ln.encode('utf-8')) + 1 for ln in lines[-args.lines:])
        actual_start = max(actual_start, before_offset - kept_bytes)
        lines = lines[-args.lines:]

    return {
        'schema': SCHEMA_VERSION,
        'source': args.source,
        'lines': lines,
        'start_offset': actual_start,
        'has_older': actual_start > 0,
    }


def cmd_read_history(paths, args):
    if args.source == 'docker':
        raise ValueError('History is not supported for docker source')
    src = paths[args.source]
    if args.file == 'active':
        filepath = src['active']
        if not os.path.isfile(filepath):
            raise FileNotFoundError('Active log file not found')
    else:
        filepath = safe_resolve_history_file(src['old_dir'], args.file)

    page = max(1, args.page)
    page_size = max(1, min(2000, args.page_size))
    start_idx = (page - 1) * page_size
    end_idx = start_idx + page_size

    matched = []
    total_matched = 0
    has_filter = bool((args.level and args.level.upper() != 'ALL') or args.query)

    def emit_block(blk):
        nonlocal total_matched
        if not blk:
            return
        if block_matches(blk, args.level, args.query, source=args.source):
            for bline in blk:
                if start_idx <= total_matched < end_idx:
                    matched.append(bline)
                total_matched += 1

    with open_log_lines(filepath) as f:
        if not has_filter:
            for line in f:
                line = line.rstrip('\n')
                if start_idx <= total_matched < end_idx:
                    matched.append(line)
                total_matched += 1
        else:
            current_block = []
            for raw_line in f:
                line = raw_line.rstrip('\n')
                if is_log_entry_start(line, source=args.source):
                    emit_block(current_block)
                    current_block = [line]
                else:
                    current_block.append(line)
                    if len(current_block) >= 10000:
                        emit_block(current_block)
                        current_block = []
            emit_block(current_block)

    return {
        'schema': SCHEMA_VERSION,
        'source': args.source,
        'file': args.file,
        'page': page,
        'page_size': page_size,
        'total_matched': total_matched,
        'has_more': end_idx < total_matched,
        'lines': matched,
    }


def cmd_stream_download(paths, args):
    if args.source == 'docker':
        raise ValueError('Stream download is not supported for docker source')
    src = paths[args.source]
    if args.file == 'active':
        filepath = src['active']
    else:
        filepath = safe_resolve_history_file(src['old_dir'], args.file)

    if not os.path.isfile(filepath):
        raise FileNotFoundError(f'File not found: {args.file}')

    remaining = args.max_bytes
    if filepath.endswith('.xz'):
        with lzma.open(filepath, 'rb') as f:
            while remaining > 0:
                chunk = f.read(min(65536, remaining))
                if not chunk:
                    break
                sys.stdout.buffer.write(chunk)
                remaining -= len(chunk)
    else:
        with open(filepath, 'rb') as f:
            while remaining > 0:
                chunk = f.read(min(65536, remaining))
                if not chunk:
                    break
                sys.stdout.buffer.write(chunk)
                remaining -= len(chunk)
    sys.stdout.buffer.flush()
    return None


def normalize_signature(logger_name, message):
    norm = message
    for pat, repl in NORMALIZE_PATTERNS:
        norm = pat.sub(repl, norm)
    raw = f'{logger_name}:{norm[:300]}'
    return hashlib.sha256(raw.encode('utf-8', errors='replace')).hexdigest()[:16]


def decode_regex_list(b64_str):
    if not b64_str:
        return []
    try:
        items = json.loads(base64.b64decode(b64_str).decode('utf-8'))
        return [re.compile(p) for p in items if isinstance(p, str) and p.strip()]
    except Exception:
        return []


def cmd_scan_errors(paths, args):
    filepath = paths['odoo']['active']
    ignore_pats = decode_regex_list(args.ignore_b64)
    watch_pats = decode_regex_list(args.watch_b64)

    container_health = {'status': 'unknown', 'restarting': False, 'oom_killed': False, 'restart_count': 0}
    try:
        proc = subprocess.run(
            ['docker', 'inspect', '--format',
             '{{.State.Status}}|{{.State.Restarting}}|{{.State.OOMKilled}}|{{.RestartCount}}',
             paths['container_name']],
            capture_output=True, text=True, timeout=10,
        )
        if proc.returncode == 0 and '|' in proc.stdout:
            st, rst, oom, cnt = proc.stdout.strip().split('|', 3)
            container_health = {
                'status': st,
                'restarting': rst.lower() == 'true',
                'oom_killed': oom.lower() == 'true',
                'restart_count': int(cnt) if cnt.isdigit() else 0,
            }
    except Exception:
        pass

    if not os.path.isfile(filepath):
        return {
            'schema': SCHEMA_VERSION,
            'inode': None,
            'offset': 0,
            'incidents': [],
            'container_health': container_health,
            'missing': True,
        }

    st = os.stat(filepath)
    cur_inode = st.st_ino
    cur_size = st.st_size

    if args.inode is not None and args.offset is not None and args.inode == cur_inode and args.offset <= cur_size:
        start_pos = args.offset
    else:
        start_pos = max(0, cur_size - args.max_bytes)

    if cur_size - start_pos > args.max_bytes:
        start_pos = cur_size - args.max_bytes

    with open(filepath, 'rb') as f:
        f.seek(start_pos)
        if start_pos > 0 and (args.inode != cur_inode or args.offset is None or args.offset != start_pos):
            f.readline()
        data = f.read(args.max_bytes)
        new_offset = f.tell()

    text = data.decode('utf-8', errors='replace')
    incidents = {}
    current_block = None

    def flush_block(blk):
        if not blk:
            return
        full_text = '\n'.join(blk['lines'])
        if any(p.search(full_text) for p in ignore_pats):
            return
        sig = normalize_signature(blk['logger'], blk['message'])
        entry = incidents.get(sig)
        if entry is None:
            incidents[sig] = {
                'signature': sig,
                'severity': blk['severity'],
                'logger': blk['logger'],
                'title': blk['message'][:180],
                'snippet': full_text[:MAX_SNIPPET_CHARS],
                'count': 1,
                'first_ts': blk['ts'],
                'last_ts': blk['ts'],
            }
        else:
            entry['count'] += 1
            entry['last_ts'] = blk['ts']
            entry['snippet'] = full_text[:MAX_SNIPPET_CHARS]

    for line in text.splitlines():
        m = ODOO_LOG_LINE_RE.match(line)
        if m:
            flush_block(current_block)
            current_block = None
            ts, _pid, lvl, _db, logger_name, msg = m.groups()
            sev = None
            if lvl in ('CRITICAL', 'ERROR'):
                sev = lvl.lower()
            elif any(p.search(line) for p in watch_pats):
                sev = 'warning'
            if sev:
                current_block = {
                    'ts': ts,
                    'severity': sev,
                    'logger': logger_name,
                    'message': msg,
                    'lines': [line],
                }
        elif is_log_entry_start(line, source='odoo'):
            flush_block(current_block)
            current_block = None
        elif current_block is not None:
            current_block['lines'].append(line)

    flush_block(current_block)

    return {
        'schema': SCHEMA_VERSION,
        'inode': cur_inode,
        'offset': new_offset,
        'incidents': list(incidents.values()),
        'container_health': container_health,
    }


def main():
    parser = argparse.ArgumentParser(prog='read-odoo-logs.sh')
    parser.add_argument('dep_dir')
    sub = parser.add_subparsers(dest='cmd', required=True)

    p_list = sub.add_parser('list')
    p_list.add_argument('--source', choices=['odoo', 'docker', 'utility'], default='odoo')

    p_tail = sub.add_parser('tail')
    p_tail.add_argument('--source', choices=['odoo', 'docker', 'utility'], default='odoo')
    p_tail.add_argument('--offset', type=int, default=None)
    p_tail.add_argument('--inode', type=int, default=None)
    p_tail.add_argument('--lines', type=int, default=200)
    p_tail.add_argument('--max-bytes', type=int, default=262144)
    p_tail.add_argument('--level', default=None)
    p_tail.add_argument('--query', default=None)
    p_tail.add_argument('--since', default=None)

    p_before = sub.add_parser('tail-before')
    p_before.add_argument('--source', choices=['odoo', 'docker', 'utility'], default='odoo')
    p_before.add_argument('--before-offset', type=int, required=True)
    p_before.add_argument('--lines', type=int, default=200)
    p_before.add_argument('--max-bytes', type=int, default=262144)
    p_before.add_argument('--level', default=None)
    p_before.add_argument('--query', default=None)

    p_hist = sub.add_parser('read-history')
    p_hist.add_argument('--source', choices=['odoo', 'utility'], default='odoo')
    p_hist.add_argument('--file', required=True)
    p_hist.add_argument('--page', type=int, default=1)
    p_hist.add_argument('--page-size', type=int, default=500)
    p_hist.add_argument('--level', default=None)
    p_hist.add_argument('--query', default=None)

    p_dl = sub.add_parser('stream-download')
    p_dl.add_argument('--source', choices=['odoo', 'utility'], default='odoo')
    p_dl.add_argument('--file', required=True)
    p_dl.add_argument('--max-bytes', type=int, default=26214400)

    p_scan = sub.add_parser('scan-errors')
    p_scan.add_argument('--inode', type=int, default=None)
    p_scan.add_argument('--offset', type=int, default=None)
    p_scan.add_argument('--max-bytes', type=int, default=2097152)
    p_scan.add_argument('--ignore-b64', default='')
    p_scan.add_argument('--watch-b64', default='')

    args = parser.parse_args()
    paths = resolve_paths(args.dep_dir)

    if args.cmd == 'list':
        out = cmd_list(paths, args)
    elif args.cmd == 'tail':
        out = cmd_tail(paths, args)
    elif args.cmd == 'tail-before':
        out = cmd_tail_before(paths, args)
    elif args.cmd == 'read-history':
        out = cmd_read_history(paths, args)
    elif args.cmd == 'stream-download':
        out = cmd_stream_download(paths, args)
    elif args.cmd == 'scan-errors':
        out = cmd_scan_errors(paths, args)
    else:
        raise ValueError(f'Unknown command: {args.cmd}')

    if out is not None:
        print(json.dumps(out))


if __name__ == '__main__':
    try:
        main()
    except Exception as exc:
        print(json.dumps({'schema': SCHEMA_VERSION, 'error': str(exc)}), file=sys.stderr)
        sys.exit(1)
PY
