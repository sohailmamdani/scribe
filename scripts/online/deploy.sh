#!/bin/bash
# Deploy to re's lingering user service. Secrets remain outside the repository.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
CONFIG_FILE=${1:?Pass an owner-only gateway config JSON file outside the repository}
DEPLOY_HOST=${SCRIBE_DEPLOY_HOST:-re}
BUILD_DIR=$(mktemp -d /tmp/scribe-online-deploy.XXXXXX)
trap 'rm -rf "$BUILD_DIR"' EXIT
(cd "$ROOT/server" && go test -race ./... && go vet ./... && GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -o "$BUILD_DIR/scribe-transcription" .)
ssh "$DEPLOY_HOST" 'install -d -m 700 ~/.local/share/scribe-transcription/staging'
scp -q "$BUILD_DIR/scribe-transcription" "$ROOT/scripts/online/scribe-transcription.service" "$DEPLOY_HOST:.local/share/scribe-transcription/staging/"
ssh "$DEPLOY_HOST" 'umask 077; cat > ~/.local/share/scribe-transcription/staging/config.json' < "$CONFIG_FILE"
ssh "$DEPLOY_HOST" 'python3 -' <<'REMOTE'
import datetime, json, os, pathlib, shutil, subprocess, time, urllib.request
home = pathlib.Path.home()
root = home/'.local/share/scribe-transcription'
stage = root/'staging'
config = home/'.config/scribe-transcription/config.json'
binary = home/'.local/lib/scribe-transcription/scribe-transcription'
unit = home/'.config/systemd/user/scribe-transcription.service'
state = root/'state.json'
backup = root/('backup-' + datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%SZ'))
os.umask(0o077)
def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout
def idle():
    if state.exists() and any(j['status'] == 'processing' for j in json.loads(state.read_text())['jobs'].values()):
        raise SystemExit('Active transcription; retry deployment when it finishes.')
def health():
    for _ in range(20):
        try:
            with urllib.request.urlopen('http://127.0.0.1:8094/scribe/v1/health', timeout=2) as r:
                if json.load(r) == {'status':'ok', 'model':'gpt-transcribe'}: return
        except Exception: pass
        time.sleep(1)
    raise RuntimeError('Gateway health failed')
try:
    if run('loginctl','show-user',str(os.getuid()),'-p','Linger','--value').strip() != 'yes':
        raise SystemExit('User lingering must be enabled before deployment.')
    serve = json.loads(run('tailscale','serve','status','--json'))
    if any(serve.get('AllowFunnel', {}).values()):
        raise SystemExit('Funnel must be disabled for this private service.')
    for port, target in [('443',8094), ('8443',8095)]:
        handlers = serve.get('Web', {}).get('re.tail31901a.ts.net:'+port, {}).get('Handlers', {})
        if handlers and handlers != {'/': {'Proxy': f'http://127.0.0.1:{target}'}}:
            raise SystemExit(f'Conflicting Serve configuration on {port}; stopped without changing it.')
        if serve.get('TCP', {}).get(port) not in (None, {'HTTPS': True}):
            raise SystemExit(f'Port {port} is already assigned to another Tailscale service.')
    cfg = json.loads((stage/'config.json').read_text())
    if not cfg.get('openai_api_key'): raise SystemExit('Missing OpenAI key')
    if not cfg.get('registration_login'): raise SystemExit('Missing allowed Tailscale registration login')
    cfg.update(listen='127.0.0.1:8094', state_path=str(state))
    cfg['registration_listen'] = '127.0.0.1:8095'
    root.chmod(0o700)
    idle()
    backup.mkdir(mode=0o700)
    for src, name in [(config,'config'), (binary,'binary'), (unit,'service')]:
        if src.exists(): shutil.copy2(src, backup/name)
    if unit.exists(): run('systemctl','--user','stop','scribe-transcription')
    try:
        idle()
        for p in (config.parent,binary.parent,unit.parent): p.mkdir(parents=True,exist_ok=True)
        config.write_text(json.dumps(cfg)); config.chmod(0o600)
        shutil.copy2(stage/'scribe-transcription',binary); binary.chmod(0o700)
        shutil.copy2(stage/'scribe-transcription.service',unit)
        run('systemctl','--user','daemon-reload')
        run('systemctl','--user','enable','--now','scribe-transcription')
        health()
        run('tailscale','serve','--bg','--https=443','http://127.0.0.1:8094')
        run('tailscale','serve','--bg','--https=8443','http://127.0.0.1:8095')
    except BaseException:
        subprocess.run(['systemctl','--user','stop','scribe-transcription'], capture_output=True)
        for dst,name in [(config,'config'),(binary,'binary'),(unit,'service')]:
            if (backup/name).exists(): shutil.copy2(backup/name,dst)
            elif dst.exists(): dst.unlink()
        run('systemctl','--user','daemon-reload')
        if (backup/'binary').exists(): run('systemctl','--user','start','scribe-transcription')
        raise
    print('Gateway running; rollback files:', backup)
finally:
    (stage/'config.json').unlink(missing_ok=True)
REMOTE
curl --connect-timeout 15 --max-time 30 --retry 5 --retry-delay 2 --retry-all-errors --fail --silent --show-error https://re.tail31901a.ts.net/scribe/v1/health
printf '\n'
curl --connect-timeout 15 --max-time 30 --fail --silent --show-error https://re.tail31901a.ts.net:8443/scribe/v1/health
printf '\n'
