#!/usr/bin/env bash
set -euo pipefail
# Category: Snapshot
# Description: Prints this deployment's snapshot drill reports and drill settings as one JSON document, for
#              Deployment Control (sudodevops_deployment_control), which runs it over SSH every hour. Read-only.
#              Only the drill keys of the .env leave the server (VALIDATOR_*, SNAPSHOT_VALIDATOR_INBOX,
#              SNAPSHOT_REMOTE_HOST, ENABLE_SNAPSHOT, and the GDRIVE_SERVICE_ACCOUNT_KEY file path, never its
#              content), the container registry settings ("registry": DOCKER_BUILD_MODE, ODOO_IMAGE_NAME,
#              DOCKER_PUSHPULL_USERNAME, and only yes or no for DOCKER_PUSH_KEY and DOCKER_PULL_KEY), the name, size and
#              time of each file in CUSTOM_SECRETS_FILES ("custom_files", never the content), the list of
#              keys read ("keys"), what is in effect for the two that may be left empty
#              ("effective", from scripts/lib/drill_defaults.sh), and a summary of each report in
#              ~/.odoo-validator/reports (or VALIDATOR_WORK_DIR/reports) of the deployment owner.
#              The automation user may run it with sudo without a password (Deployment Control's setup.sh adds
#              it to /etc/sudoers.d/99-odoo-deployment, with no arguments allowed); it then reads everything as
#              the deployment owner, never as root.
# Usage: sudo ./scripts/read-drill-reports.sh   (or ./scripts/read-drill-reports.sh as the deployment owner)
# Dependencies: python3, stat, sudo (only when run as root for another owner)
# Keep the Python below the same as REMOTE_COLLECT_SCRIPT in sudodevops_deployment_control
# (models/snapshot_drill_tools.py): Deployment Control reads this output with schema 1.

if [ "$#" -ne 0 ]; then
  echo "Error: read-drill-reports.sh takes no arguments." >&2
  exit 1
fi

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
DEPLOYMENT_DIR=$(cd "$SCRIPT_DIR/.." && pwd -P)
OWNER=$(stat -c '%U' "$DEPLOYMENT_DIR")
ME=$(id -un)

IFS= read -r -d '' COLLECTOR <<'PY' || true
import glob, json, os, re, shlex, stat, subprocess, sys
dep = sys.argv[1].rstrip('/') or '/'
svc = os.path.basename(dep)
KEYS = ('VALIDATOR_WORKER', 'VALIDATOR_MIN_INTERVAL_HOURS', 'VALIDATOR_BOOT_STRICT', 'SNAPSHOT_VALIDATOR_INBOX', 'SNAPSHOT_REMOTE_HOST', 'VALIDATOR_WORK_DIR', 'ENABLE_SNAPSHOT', 'GDRIVE_SERVICE_ACCOUNT_KEY')
LIMIT = 50

def clean(v):
    # Same as docker-odoo's env_get: the comment, surrounding blanks and quotes go
    v = re.sub(r'\s*#.*', '', v).strip()
    if v[:1] in ('"', "'"):
        v = v[1:]
    if v[-1:] in ('"', "'"):
        v = v[:-1]
    return v

# registry: the container registry settings as setup.sh reads them (the text up to the next '=', blanks trimmed,
# quotes and comments kept). Only yes or no leaves the server for the push key and the pull key.
REGISTRY_KEYS = ('DOCKER_BUILD_MODE', 'ODOO_IMAGE_NAME', 'DOCKER_PUSHPULL_USERNAME', 'DOCKER_PUSH_KEY', 'DOCKER_PULL_KEY')
reg = {k: [] for k in REGISTRY_KEYS}
# custom_files: the files in CUSTOM_SECRETS_FILES as setup.sh reads them (the first line, split at each comma). Only name, size
# and time leave the server, never the content.
SECRET_NAME = r'[A-Za-z0-9][A-Za-z0-9._-]*'
secret_list = None
# gdrive_set: snapshots are uploaded to Google Drive (a key or a token is set). Only yes or no leaves the server.
settings, env_readable, gdrive_set = {}, True, False
try:
    with open(os.path.join(dep, '.env'), errors='replace') as f:
        for line in f:
            line = line.rstrip('\n')
            k = line.split('=', 1)[0]
            if k in KEYS and '=' in line:
                settings[k] = clean(line.split('=', 1)[1])
            if k in ('GDRIVE_SERVICE_ACCOUNT_KEY', 'GDRIVE_ACCESS_TOKEN') and '=' in line and clean(line.split('=', 1)[1]):
                gdrive_set = True
            if k in REGISTRY_KEYS and '=' in line:
                reg[k].append(line.split('=')[1].strip())
            if k == 'CUSTOM_SECRETS_FILES' and '=' in line and secret_list is None:
                secret_list = line.split('=')[1].strip()
except (IOError, OSError):
    env_readable, gdrive_set = False, None
registry = {
    'build_mode': ' '.join(reg['DOCKER_BUILD_MODE']),
    'image_name': ' '.join(reg['ODOO_IMAGE_NAME']),
    'username': ' '.join(reg['DOCKER_PUSHPULL_USERNAME']),
    'push_key_set': any(reg['DOCKER_PUSH_KEY']),
    'pull_key_set': any(reg['DOCKER_PULL_KEY']),
} if env_readable else None

def custom_secrets(raw):
    out = {}
    for part in raw.split(','):
        try:
            name = ' '.join(shlex.split(part))
        except ValueError:
            name = part.strip()
        if not name or name in out:
            continue
        out[name] = item = {'name': name[:255], 'exists': None, 'size': None, 'mtime': None}
        if not re.fullmatch(SECRET_NAME, name) or '..' in name:
            continue
        try:
            st = os.stat(os.path.join(dep, '.secrets', name))
            item.update(exists=stat.S_ISREG(st.st_mode), size=st.st_size, mtime=int(st.st_mtime))
        except FileNotFoundError:
            item['exists'] = False
        except OSError:
            pass
    return list(out.values())[:LIMIT]

wd = settings.get('VALIDATOR_WORK_DIR') or os.path.join(os.path.expanduser('~'), '.odoo-validator')
rdir = os.path.join(wd, 'reports')

def message(s):
    d = s.get('details')
    if isinstance(d, dict):
        m = d.get('message')
        if not m:
            m = json.dumps(d, sort_keys=True)
    else:
        m = d
    return str(m if m is not None else '')[:500]

runs = []
for p in glob.glob(os.path.join(rdir, '*.json')):
    n = os.path.basename(p)
    if n.startswith('latest-') or n.startswith('.') or os.path.islink(p):
        continue
    try:
        if os.path.getsize(p) > 2000000:
            continue
        with open(p) as f:
            r = json.load(f)
    except Exception:
        continue
    if not isinstance(r, dict) or r.get('service') != svc:
        continue
    stages = [s for s in (r.get('stages') or []) if isinstance(s, dict)] if isinstance(r.get('stages'), list) else []
    bad = [s for s in stages if s.get('status') in ('fail', 'error')]
    warns = [s for s in stages if s.get('status') == 'warn']
    src = r.get('source') if isinstance(r.get('source'), dict) else {}
    rem = r.get('remote') if isinstance(r.get('remote'), dict) else {}
    runs.append({
        'name': n,
        'result': r.get('result'),
        'level': r.get('level'),
        'archive': r.get('archive'),
        'sha256': r.get('sha256'),
        'started_at': r.get('started_at'),
        'finished_at': r.get('finished_at'),
        'duration_seconds': r.get('duration_seconds'),
        'odoo_version': r.get('odoo_version'),
        'source_kind': src.get('kind'),
        'remote_host': rem.get('host'),
        'record_published': r.get('record_published'),
        'failed_stage': bad[0].get('name') if bad else None,
        'failed_message': message(bad[0]) if bad else None,
        'warning_count': len(warns),
        'warnings': ['%s: %s' % (s.get('name'), message(s)[:300]) for s in warns[:5]],
    })
runs.sort(key=lambda x: (str(x.get('started_at') or ''), x['name']))

def effective():
    # What is in effect for VALIDATOR_WORKER and SNAPSHOT_VALIDATOR_INBOX, decided by this deployment's
    # docker-odoo (scripts/lib/drill_defaults.sh: an empty value is automatic), so it matches what setup,
    # the worker and the snapshot tool do. None when that docker-odoo is older.
    lib = os.path.join(dep, 'scripts', 'lib', 'drill_defaults.sh')
    if not os.path.isfile(lib):
        return None
    # each setting twice: as it is in .env, and as it would be if left empty (automatic)
    sh = ('source "$1" || exit 3; out() { printf "%s\\t%s\\t%s\\n" "$DRILL_VALUE" "$DRILL_AUTO" "$DRILL_REASON"; }; '
          'drill_resolve_worker "$2" "$3" "$4"; out; drill_resolve_worker "" "$3" "$4"; out; '
          'drill_resolve_inbox "$5" "$4"; out; drill_resolve_inbox "" "$4"; out')
    args = [settings.get(k, '') for k in ('VALIDATOR_WORKER', 'ENABLE_SNAPSHOT', 'SNAPSHOT_REMOTE_HOST', 'SNAPSHOT_VALIDATOR_INBOX')]
    try:
        p = subprocess.run(['bash', '-c', sh, 'drill', lib] + args, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, universal_newlines=True, timeout=30)
    except Exception:
        return None
    lines = [line.split('\t', 2) for line in p.stdout.splitlines()]
    if p.returncode != 0 or len(lines) != 4 or any(len(x) != 3 or x[0] not in ('true', 'false') for x in lines):
        return None
    out = {}
    for key, now, auto in (('VALIDATOR_WORKER', lines[0], lines[1]), ('SNAPSHOT_VALIDATOR_INBOX', lines[2], lines[3])):
        out[key] = {'value': now[0] == 'true', 'auto': now[1] == 'true', 'reason': now[2][:300],
                    'auto_value': auto[0] == 'true', 'auto_reason': auto[2][:300]}
    return out

def read_snapshot_status():
    p = os.path.join(os.path.expanduser('~'), '.odoo-snapshots', svc, 'status.json')
    try:
        if os.path.islink(p) or os.path.getsize(p) > 100000:
            return None
        with open(p) as f:
            st = json.load(f)
    except Exception:
        return None
    if not isinstance(st, dict) or st.get('service') != svc:
        return None
    return {
        'last_run_at': st.get('last_run_at'),
        'last_run_status': st.get('last_run_status'),
        'last_run_mode': st.get('last_run_mode'),
        'last_run_archive': st.get('last_run_archive'),
        'last_run_error': st.get('last_run_error'),
        'last_gdrive_upload_at': st.get('last_gdrive_upload_at'),
        'last_gdrive_attempt_at': st.get('last_gdrive_attempt_at'),
        'last_gdrive_status': st.get('last_gdrive_status'),
        'last_gdrive_file_name': st.get('last_gdrive_file_name'),
        'last_gdrive_file_id': st.get('last_gdrive_file_id'),
        'last_gdrive_error': st.get('last_gdrive_error'),
    }

def read_recheck():
    # validate-snapshot-worker.sh's note that the newest snapshot is still the one the last pass or fail proved
    p = os.path.join(wd, 'checks', svc + '.json')
    try:
        if os.path.islink(p) or os.path.getsize(p) > 10000:
            return None
        with open(p) as f:
            r = json.load(f)
    except Exception:
        return None
    if not isinstance(r, dict) or r.get('service') != svc:
        return None
    return {k: r.get(k) for k in ('sha256', 'checked_at', 'proven_result', 'proven_started_at')}

print(json.dumps({
    'schema': 1,
    'service': svc,
    'env_readable': env_readable,
    'keys': list(KEYS),
    'settings': settings,
    'reports_dir': rdir,
    'reports_dir_exists': os.path.isdir(rdir),
    'worker_installed': os.path.exists('/etc/cron.d/validate-snapshot-' + re.sub(r'[^A-Za-z0-9_-]', '_', svc)),
    'worker_script': os.path.exists(os.path.join(dep, 'scripts', 'validate-snapshot-worker.sh')),
    'effective': effective(),
    'snapshot_status': read_snapshot_status(),
    'gdrive_set': gdrive_set,
    'registry': registry,
    'custom_files': custom_secrets(secret_list or '') if env_readable else None,
    'recheck': read_recheck(),
    'runs': runs[-LIMIT:],
}))
PY

cd /
if [ "$OWNER" = "$ME" ]; then
  printf '%s\n' "$COLLECTOR" | python3 -I - "$DEPLOYMENT_DIR"
elif [ "$(id -u)" -eq 0 ] && [ -n "$OWNER" ] && [ "$OWNER" != "UNKNOWN" ]; then
  printf '%s\n' "$COLLECTOR" | sudo -H -u "$OWNER" python3 -I - "$DEPLOYMENT_DIR"
else
  echo "Error: run read-drill-reports.sh with sudo, or as the deployment owner ($OWNER)." >&2
  exit 1
fi
