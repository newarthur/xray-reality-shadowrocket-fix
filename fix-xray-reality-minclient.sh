#!/usr/bin/env bash
set -Eeuo pipefail

# Safely set one enabled VLESS/TCP/REALITY inbound's minClientVer to 0.0.0
# on a standard 3x-ui installation. Default target port: 443.
#
# Usage:
#   bash fix-xray-reality-minclient.sh [--dry-run] [PORT]
#
# Optional environment overrides (mainly for nonstandard paths/testing):
#   XUI_DB, XRAY_CONFIG, XRAY_BIN, XUI_SERVICE, BACKUP_ROOT

DRY_RUN=0
if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=1
  shift
fi
PORT="${1:-443}"
[[ "$PORT" =~ ^[0-9]+$ ]] && (( PORT >= 1 && PORT <= 65535 )) || {
  echo "ERROR: invalid port: $PORT" >&2
  exit 2
}

DB="${XUI_DB:-/etc/x-ui/x-ui.db}"
CFG="${XRAY_CONFIG:-/usr/local/x-ui/bin/config.json}"
XRAY="${XRAY_BIN:-/usr/local/x-ui/bin/xray-linux-amd64}"
SERVICE="${XUI_SERVICE:-x-ui.service}"
BACKUP_ROOT="${BACKUP_ROOT:-/root}"
TEST_MODE="${XUI_FIX_TEST_MODE:-0}"

if [[ "$TEST_MODE" != "1" && "$(id -u)" -ne 0 ]]; then
  echo "ERROR: run as root" >&2
  exit 2
fi
for p in "$DB" "$CFG" "$XRAY"; do
  [[ -e "$p" ]] || { echo "ERROR: missing required path: $p" >&2; exit 2; }
done
[[ -x "$XRAY" ]] || { echo "ERROR: Xray binary is not executable: $XRAY" >&2; exit 2; }
command -v python3 >/dev/null || { echo "ERROR: python3 is required" >&2; exit 2; }
if [[ "$TEST_MODE" != "1" ]]; then
  command -v systemctl >/dev/null || { echo "ERROR: systemctl is required" >&2; exit 2; }
  command -v ss >/dev/null || { echo "ERROR: ss is required" >&2; exit 2; }
fi

export PORT DB CFG XRAY SERVICE BACKUP_ROOT TEST_MODE

echo "=== Preflight (read-only) ==="
set +e
python3 - <<'PY'
import hashlib, json, os, sqlite3, sys
from pathlib import Path

port = int(os.environ['PORT'])
db = os.environ['DB']
cfg_path = Path(os.environ['CFG'])

def digest(obj):
    raw = json.dumps(obj, sort_keys=True, separators=(',', ':'), ensure_ascii=False)
    return hashlib.sha256(raw.encode()).hexdigest()[:16]

try:
    con = sqlite3.connect(f'file:{db}?mode=ro', uri=True)
    con.row_factory = sqlite3.Row
    integrity = con.execute('pragma integrity_check').fetchone()[0]
    rows = con.execute(
        "select id, enable, port, protocol, stream_settings from inbounds "
        "where enable=1 and port=? and lower(protocol)='vless'", (port,)
    ).fetchall()
finally:
    try: con.close()
    except Exception: pass

if integrity != 'ok':
    print(f'ERROR: SQLite integrity_check={integrity}', file=sys.stderr)
    sys.exit(3)

candidates = []
for row in rows:
    try:
        ss = json.loads(row['stream_settings'] or '{}')
    except Exception:
        continue
    if ss.get('security') == 'reality' and ss.get('network') in ('tcp', 'raw'):
        candidates.append((row, ss))

if len(candidates) != 1:
    print(f'ERROR: expected exactly one enabled VLESS/TCP/REALITY inbound on port {port}; found {len(candidates)}', file=sys.stderr)
    for row, _ in candidates:
        print(f'candidate: id={row["id"]} port={row["port"]} protocol={row["protocol"]}', file=sys.stderr)
    sys.exit(3)

row, db_ss = candidates[0]
db_rs = db_ss.get('realitySettings') or {}
if not isinstance(db_rs, dict):
    print('ERROR: database realitySettings is not an object', file=sys.stderr)
    sys.exit(3)

try:
    cfg = json.loads(cfg_path.read_text())
except Exception as e:
    print(f'ERROR: cannot parse generated config: {e}', file=sys.stderr)
    sys.exit(3)

cfg_matches = [
    ib for ib in cfg.get('inbounds', [])
    if ib.get('port') == port
    and str(ib.get('protocol', '')).lower() == 'vless'
    and ib.get('streamSettings', {}).get('security') == 'reality'
    and ib.get('streamSettings', {}).get('network') in ('tcp', 'raw')
]
if len(cfg_matches) != 1:
    print(f'ERROR: expected exactly one generated VLESS/TCP/REALITY inbound on port {port}; found {len(cfg_matches)}', file=sys.stderr)
    sys.exit(3)

cfg_rs = cfg_matches[0]['streamSettings'].get('realitySettings') or {}
db_server_rs = {k: v for k, v in db_rs.items() if k != 'settings'}
settings = db_rs.get('settings') or {}

print(f'target_inbound_id={row["id"]}')
print(f'target_port={port}')
print(f'db_minClientVer={db_rs.get("minClientVer", "")!r}')
print(f'generated_minClientVer={cfg_rs.get("minClientVer", "")!r}')
print(f'fingerprint={settings.get("fingerprint", "")!r}')
print(f'mldsa65Seed_present={bool(db_rs.get("mldsa65Seed"))}')
print(f'mldsa65Verify_present={bool(settings.get("mldsa65Verify"))}')
print(f'serverNames_count={len(db_rs.get("serverNames") or [])}')
print(f'shortIds_count={len(db_rs.get("shortIds") or [])}')
print(f'db_server_reality_signature={digest(db_server_rs)}')
print(f'generated_server_reality_signature={digest(cfg_rs)}')
print(f'db_generated_match={db_server_rs == cfg_rs}')

already = (
    db_rs.get('minClientVer') == '0.0.0'
    and cfg_rs.get('minClientVer') == '0.0.0'
    and db_server_rs == cfg_rs
)
if already:
    print('RESULT: already fixed and synchronized; no change needed')
    sys.exit(20)
PY
preflight_rc=$?
set -e
if [[ "$preflight_rc" -eq 20 ]]; then
  if [[ "$TEST_MODE" != "1" ]]; then
    "$XRAY" run -test -config "$CFG"
    systemctl is-active --quiet "$SERVICE"
  fi
  exit 0
elif [[ "$preflight_rc" -ne 0 ]]; then
  exit "$preflight_rc"
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "RESULT: dry-run complete; changes would be required, but nothing was modified"
  exit 0
fi

TS="$(TZ=Asia/Shanghai date +%Y%m%d-%H%M%S)"
BACKUP_DIR="$BACKUP_ROOT/x-ui-reality-minclient-backup-$TS"
mkdir -m 700 "$BACKUP_DIR"
export BACKUP_DIR

echo "=== Creating consistent backup: $BACKUP_DIR ==="
python3 - <<'PY'
import hashlib, json, os, shutil, sqlite3
from datetime import datetime
from pathlib import Path

src_db = Path(os.environ['DB'])
cfg = Path(os.environ['CFG'])
out = Path(os.environ['BACKUP_DIR'])
service = os.environ['SERVICE']

s = sqlite3.connect(f'file:{src_db}?mode=ro', uri=True)
d = sqlite3.connect(out / 'x-ui.db')
s.backup(d)
d.close(); s.close()
shutil.copy2(cfg, out / 'xray-config.json')
unit = Path('/etc/systemd/system') / service
if unit.exists():
    shutil.copy2(unit, out / service)
for p in out.iterdir():
    if p.is_file():
        os.chmod(p, 0o600)

con = sqlite3.connect(f'file:{src_db}?mode=ro', uri=True)
con.row_factory = sqlite3.Row
row = con.execute(
    "select id, port, protocol, stream_settings from inbounds "
    "where enable=1 and port=? and lower(protocol)='vless'",
    (int(os.environ['PORT']),)
).fetchone()
con.close()
ss = json.loads(row['stream_settings'])
rs = ss.get('realitySettings') or {}
backup_db = out / 'x-ui.db'
check = sqlite3.connect(f'file:{backup_db}?mode=ro', uri=True)
integrity = check.execute('pragma integrity_check').fetchone()[0]
check.close()
if integrity != 'ok':
    raise SystemExit(f'backup integrity_check={integrity}')
manifest = '\n'.join([
    f'created_at={datetime.now().astimezone().isoformat()}',
    f'inbound_id={row["id"]}',
    f'port={row["port"]}',
    f'protocol={row["protocol"]}',
    f'pre_minClientVer={rs.get("minClientVer", "")}',
    f'stream_settings_sha256={hashlib.sha256(row["stream_settings"].encode()).hexdigest()}',
    f'db_backup_sha256={hashlib.sha256(backup_db.read_bytes()).hexdigest()}',
    f'config_backup_sha256={hashlib.sha256((out / "xray-config.json").read_bytes()).hexdigest()}',
    f'backup_integrity={integrity}',
]) + '\n'
(out / 'manifest.txt').write_text(manifest)
os.chmod(out / 'manifest.txt', 0o600)
print('backup_integrity=ok')
PY

MUTATED=0
rollback() {
  local rc=$?
  trap - ERR
  if [[ "$MUTATED" -eq 1 ]]; then
    echo "ERROR: validation failed; rolling back from $BACKUP_DIR" >&2
    if [[ "$TEST_MODE" != "1" ]]; then
      systemctl stop "$SERVICE" || true
    fi
    cp -a "$BACKUP_DIR/x-ui.db" "$DB"
    cp -a "$BACKUP_DIR/xray-config.json" "$CFG"
    if [[ "$TEST_MODE" != "1" ]]; then
      systemctl start "$SERVICE" || true
      sleep 3
      echo "rollback_service_state=$(systemctl is-active "$SERVICE" || true)" >&2
    fi
  fi
  exit "$rc"
}
trap rollback ERR
MUTATED=1

echo "=== Applying the single approved semantic change ==="
python3 - <<'PY'
import copy, json, os, sqlite3, tempfile
from pathlib import Path

port = int(os.environ['PORT'])
db = os.environ['DB']
cfg_path = Path(os.environ['CFG'])

con = sqlite3.connect(db, timeout=30)
con.row_factory = sqlite3.Row
try:
    con.execute('BEGIN IMMEDIATE')
    rows = con.execute(
        "select id, stream_settings from inbounds "
        "where enable=1 and port=? and lower(protocol)='vless'", (port,)
    ).fetchall()
    candidates = []
    for row in rows:
        ss = json.loads(row['stream_settings'] or '{}')
        if ss.get('security') == 'reality' and ss.get('network') in ('tcp', 'raw'):
            candidates.append((row, ss))
    if len(candidates) != 1:
        raise RuntimeError(f'target count changed during transaction: {len(candidates)}')
    row, old_ss = candidates[0]
    new_ss = copy.deepcopy(old_ss)
    new_ss['realitySettings']['minClientVer'] = '0.0.0'
    expected = copy.deepcopy(old_ss)
    expected['realitySettings']['minClientVer'] = '0.0.0'
    if expected != new_ss:
        raise RuntimeError('unexpected semantic change')
    new_text = json.dumps(new_ss, separators=(',', ':'), ensure_ascii=False)
    cur = con.execute('update inbounds set stream_settings=? where id=?', (new_text, row['id']))
    if cur.rowcount != 1:
        raise RuntimeError(f'unexpected updated row count: {cur.rowcount}')
    con.commit()
except Exception:
    con.rollback()
    raise
finally:
    con.close()

# Re-read committed DB state and synchronize the generated server-side Reality object.
con = sqlite3.connect(f'file:{db}?mode=ro', uri=True)
con.row_factory = sqlite3.Row
row = con.execute('select stream_settings from inbounds where id=?', (row['id'],)).fetchone()
con.close()
db_ss = json.loads(row['stream_settings'])
db_rs = db_ss['realitySettings']
server_rs = {k: v for k, v in db_rs.items() if k != 'settings'}
if server_rs.get('minClientVer') != '0.0.0':
    raise RuntimeError('database read-back minClientVer mismatch')

cfg = json.loads(cfg_path.read_text())
matches = [
    ib for ib in cfg.get('inbounds', [])
    if ib.get('port') == port
    and str(ib.get('protocol', '')).lower() == 'vless'
    and ib.get('streamSettings', {}).get('security') == 'reality'
    and ib.get('streamSettings', {}).get('network') in ('tcp', 'raw')
]
if len(matches) != 1:
    raise RuntimeError(f'generated config target count changed: {len(matches)}')
matches[0]['streamSettings']['realitySettings'] = server_rs

st = cfg_path.stat()
text = json.dumps(cfg, ensure_ascii=False, indent=2) + '\n'
fd, tmp = tempfile.mkstemp(prefix='.config.json.', dir=str(cfg_path.parent))
try:
    os.fchmod(fd, st.st_mode & 0o777)
    try: os.fchown(fd, st.st_uid, st.st_gid)
    except PermissionError: pass
    with os.fdopen(fd, 'w') as f:
        f.write(text)
        f.flush(); os.fsync(f.fileno())
    os.replace(tmp, cfg_path)
    dirfd = os.open(cfg_path.parent, os.O_DIRECTORY)
    try: os.fsync(dirfd)
    finally: os.close(dirfd)
finally:
    if os.path.exists(tmp): os.unlink(tmp)
print('db_minClientVer=0.0.0')
print('generated_minClientVer=0.0.0')
print('credentials_redacted=true')
PY

echo "=== Validating generated Xray config ==="
"$XRAY" run -test -config "$CFG"

if [[ "$TEST_MODE" != "1" ]]; then
  echo "=== Restarting $SERVICE (brief proxy interruption expected) ==="
  systemctl restart "$SERVICE"
  ready=0
  for _ in $(seq 1 30); do
    if systemctl is-active --quiet "$SERVICE" && \
       ss -H -lnt "sport = :$PORT" | python3 -c 'import sys; raise SystemExit(0 if any(True for _ in sys.stdin) else 1)'; then
      ready=1
      break
    fi
    sleep 1
  done
  [[ "$ready" -eq 1 ]] || { echo "ERROR: service or port $PORT did not become ready" >&2; false; }
fi

echo "=== Final synchronization verification ==="
python3 - <<'PY'
import hashlib, json, os, sqlite3
from pathlib import Path
port = int(os.environ['PORT'])
db = os.environ['DB']; cfg_path = Path(os.environ['CFG'])
con = sqlite3.connect(f'file:{db}?mode=ro', uri=True); con.row_factory = sqlite3.Row
rows = con.execute(
    "select stream_settings from inbounds where enable=1 and port=? and lower(protocol)='vless'", (port,)
).fetchall(); con.close()
db_matches = []
for row in rows:
    ss = json.loads(row['stream_settings'] or '{}')
    if ss.get('security') == 'reality' and ss.get('network') in ('tcp', 'raw'):
        db_matches.append(ss['realitySettings'])
if len(db_matches) != 1: raise SystemExit('final DB target mismatch')
db_rs = db_matches[0]; server_rs = {k: v for k, v in db_rs.items() if k != 'settings'}
cfg = json.loads(cfg_path.read_text())
cm = [ib['streamSettings']['realitySettings'] for ib in cfg.get('inbounds', [])
      if ib.get('port') == port and str(ib.get('protocol', '')).lower() == 'vless'
      and ib.get('streamSettings', {}).get('security') == 'reality'
      and ib.get('streamSettings', {}).get('network') in ('tcp', 'raw')]
if len(cm) != 1: raise SystemExit('final generated-config target mismatch')
print('db_minClientVer=', repr(db_rs.get('minClientVer')))
print('generated_minClientVer=', repr(cm[0].get('minClientVer')))
print('db_generated_match=', server_rs == cm[0])
print('privateKey_match=', server_rs.get('privateKey') == cm[0].get('privateKey'))
print('mldsa65Seed_present=', bool(server_rs.get('mldsa65Seed')))
print('server_reality_signature=', hashlib.sha256(json.dumps(server_rs, sort_keys=True, separators=(',', ':')).encode()).hexdigest()[:16])
if db_rs.get('minClientVer') != '0.0.0' or cm[0].get('minClientVer') != '0.0.0' or server_rs != cm[0]:
    raise SystemExit('final synchronization check failed')
PY

if [[ "$TEST_MODE" != "1" ]]; then
  systemctl is-active --quiet "$SERVICE"
  echo "service_state=active"
  echo "listener_port=$PORT"
  ss -H -lntp "sport = :$PORT"
fi

MUTATED=0
trap - ERR

echo "RESULT: SUCCESS"
echo "backup_dir=$BACKUP_DIR"
echo "Next: refresh/re-import the current node in Shadowrocket and test it."
echo "Rollback (only if needed): stop $SERVICE, restore x-ui.db and xray-config.json from the backup, then start $SERVICE."
