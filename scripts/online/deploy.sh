#!/bin/bash
# Deploy the isolated service; configuration contains secrets and must be outside the repo.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
CONFIG_FILE=${1:?Pass an owner-only gateway config JSON file outside the repository}
HOST=${SCRIBE_DEPLOY_HOST:-root@myarchive.ai}
IDENTITY=${SCRIBE_DEPLOY_KEY:-$HOME/.ssh/hostinger}
BUILD_DIR=$(mktemp -d /tmp/scribe-online-deploy.XXXXXX)
trap 'rm -rf "$BUILD_DIR"' EXIT
(cd "$ROOT/server" && go test -race ./... && go vet ./... && GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -o "$BUILD_DIR/scribe-transcription" .)
ssh -i "$IDENTITY" "$HOST" 'install -d -m 700 /root/scribe-transcription-staging'
scp -q -i "$IDENTITY" "$BUILD_DIR/scribe-transcription" "$ROOT/scripts/online/scribe-transcription.service" "$ROOT/scripts/online/nginx.conf" "$HOST:/root/scribe-transcription-staging/"
ssh -i "$IDENTITY" "$HOST" 'umask 077; cat > /root/scribe-transcription-staging/config.json' < "$CONFIG_FILE"
ssh -i "$IDENTITY" "$HOST" 'bash -s' <<'REMOTE'
set -euo pipefail
STAGE=/root/scribe-transcription-staging
BACKUP=/root/scribe-transcription-backup-$(date -u +%Y%m%dT%H%M%SZ)
install -d -m 700 "$BACKUP"
cp -p /etc/nginx/sites-available/bookmarkhub "$BACKUP/nginx"
if [[ -e /opt/scribe-transcription/scribe-transcription ]]; then cp -p /opt/scribe-transcription/scribe-transcription "$BACKUP/binary"; fi
if [[ -e /etc/systemd/system/scribe-transcription.service ]]; then cp -p /etc/systemd/system/scribe-transcription.service "$BACKUP/service"; fi
if [[ -e /etc/nginx/snippets/scribe-transcription.conf ]]; then cp -p /etc/nginx/snippets/scribe-transcription.conf "$BACKUP/snippet"; fi
if [[ -e /etc/scribe-transcription/config.json ]]; then cp -p /etc/scribe-transcription/config.json "$BACKUP/config"; fi
rollback() {
    systemctl stop scribe-transcription 2>/dev/null || true
    cp -p "$BACKUP/nginx" /etc/nginx/sites-available/bookmarkhub
    if [[ -f "$BACKUP/snippet" ]]; then cp -p "$BACKUP/snippet" /etc/nginx/snippets/scribe-transcription.conf; fi
    if [[ -f "$BACKUP/binary" ]]; then cp -p "$BACKUP/binary" /opt/scribe-transcription/scribe-transcription; fi
    if [[ -f "$BACKUP/service" ]]; then cp -p "$BACKUP/service" /etc/systemd/system/scribe-transcription.service; fi
    if [[ -f "$BACKUP/config" ]]; then cp -p "$BACKUP/config" /etc/scribe-transcription/config.json; fi
    systemctl daemon-reload
    if [[ -f "$BACKUP/binary" ]]; then systemctl restart scribe-transcription; else systemctl disable --now scribe-transcription || true; fi
    nginx -t && systemctl reload nginx
    rm -f "$STAGE/config.json"
}
trap rollback ERR
id scribe-transcription >/dev/null 2>&1 || useradd --system --home /var/lib/scribe-transcription --shell /usr/sbin/nologin scribe-transcription
install -d -m 755 /opt/scribe-transcription
install -d -m 750 -o root -g scribe-transcription /etc/scribe-transcription
install -d -m 700 -o scribe-transcription -g scribe-transcription /var/lib/scribe-transcription
systemctl stop scribe-transcription 2>/dev/null || true
install -m 755 "$STAGE/scribe-transcription" /opt/scribe-transcription/scribe-transcription
install -m 640 -o root -g scribe-transcription "$STAGE/config.json" /etc/scribe-transcription/config.json
rm -f "$STAGE/config.json"
install -m 644 "$STAGE/scribe-transcription.service" /etc/systemd/system/scribe-transcription.service
install -m 644 "$STAGE/nginx.conf" /etc/nginx/snippets/scribe-transcription.conf
python3 - <<'PY'
from pathlib import Path
p=Path('/etc/nginx/sites-available/bookmarkhub')
s=p.read_text()
line='    include /etc/nginx/snippets/scribe-transcription.conf;\n'
if line not in s:
    anchor='    # New Go backend API\n'
    if s.count(anchor)!=1: raise SystemExit('Unexpected nginx layout; stopped without editing')
    p.write_text(s.replace(anchor,line+'\n'+anchor))
PY
nginx -t
systemctl daemon-reload
systemctl enable --now scribe-transcription
for i in $(seq 1 20); do
    if curl -fsS http://127.0.0.1:8094/scribe/v1/health >/dev/null; then break; fi
    sleep 1
done
curl -fsS http://127.0.0.1:8094/scribe/v1/health
systemctl reload nginx
printf '\nRollback files: %s\n' "$BACKUP"
REMOTE
python3 - <<'PYHEALTH'
import json, time, urllib.request
for attempt in range(20):
    try:
        with urllib.request.urlopen('https://myarchive.ai/scribe/v1/health', timeout=10) as response:
            data = json.load(response)
        if data == {'status': 'ok', 'model': 'gpt-transcribe'}:
            print('Public transcription health verified')
            break
    except Exception:
        pass
    time.sleep(1)
else:
    raise SystemExit('Public transcription health check failed')
with urllib.request.urlopen('https://myarchive.ai/api/v1/health', timeout=10) as response:
    data = json.load(response)
if data.get('data', {}).get('status') != 'healthy':
    raise SystemExit('MyArchive health check failed')
print('MyArchive health verified')
PYHEALTH
