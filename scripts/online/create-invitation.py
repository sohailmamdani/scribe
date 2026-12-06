#!/usr/bin/env python3
"""Create a private, one-use setup QR page. No invitation is printed or uploaded."""
import argparse
import base64
import html
import os
from pathlib import Path
import subprocess


def issue(host, identity):
    # This operator CLI writes the service state. Stop it briefly; refuse to interrupt a paid call.
    remote = r'''
import json, pathlib, subprocess, sys
home = pathlib.Path.home()
p = home/'.local/share/scribe-transcription/state.json'
s = json.loads(p.read_text())
if any(j['status'] == 'processing' for j in s['jobs'].values()):
    raise SystemExit('A transcription is active. Retry invitation creation after it finishes.')
subprocess.run(['systemctl', '--user', 'stop', 'scribe-transcription'], check=True)
try:
    # Check again after stop so a request racing the first check is not silently replayed.
    s = json.loads(p.read_text())
    if any(j['status'] == 'processing' for j in s['jobs'].values()):
        raise SystemExit('A transcription started during setup. Service restarted; retry later.')
    r = subprocess.run([str(home/'.local/lib/scribe-transcription/scribe-transcription'), '-config', str(home/'.config/scribe-transcription/config.json'), '-invite'], capture_output=True, text=True, check=True)
    sys.stdout.write(r.stdout)
finally:
    subprocess.run(['systemctl', '--user', 'start', 'scribe-transcription'], check=True)
'''
    ssh = ['ssh'] + (['-i', str(identity)] if identity else [])
    result = subprocess.run(ssh + [host, 'python3 -'], input=remote,
                            capture_output=True, text=True)
    if result.returncode:
        raise SystemExit('Invitation creation failed. Check service status; no code was displayed.')
    code = result.stdout.strip()
    if len(code) != 64 or any(c not in '0123456789abcdef' for c in code):
        raise SystemExit('Service did not return a valid invitation.')
    return code


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--host', default='re')
    parser.add_argument('--identity', type=Path)
    parser.add_argument('--output', type=Path, default=Path.home()/'.local/share/scribe/online-setup.html')
    args = parser.parse_args()
    code = issue(args.host, args.identity)
    url = 'scribe://online-setup#' + code
    qr = subprocess.run(['swift', str(Path(__file__).with_name('qr.swift'))], input=url.encode(),
                        capture_output=True, check=True).stdout
    page = '''<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Connect Scribe online dictation</title><style>body{font:18px system-ui;max-width:620px;margin:40px auto;padding:24px;line-height:1.5}img{width:320px;max-width:100%;image-rendering:pixelated}code{display:block;overflow-wrap:anywhere;padding:12px;background:#eee}a{color:#4541c7}</style>
<h1>Connect your iPhone</h1><p>Build 72 or newer connects automatically: select OpenAI · Online in Keyboard Settings with Tailscale connected. This invitation is only needed for builds 69–71. Scan this QR code with your iPhone Camera, open Scribe, then tap <b>Connect and enable online dictation</b>.</p>
<img alt="Private one-time setup QR" src="data:image/png;base64,''' + base64.b64encode(qr).decode() + '''">
<p><a href="''' + html.escape(url, quote=True) + '''">Open setup in Scribe on this device</a></p>
<p>Or paste this code into Scribe → Keyboard Settings → OpenAI · Online:</p><code>''' + code + '''</code>
<p>This invitation works once and expires in 24 hours. Keep this page private and delete it after connecting. The OpenAI API key stays on the server.</p>'''
    args.output.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd = os.open(args.output, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'w') as f:
        f.write(page)
    os.chmod(args.output, 0o600)
    print('Private setup page:', args.output)


if __name__ == '__main__':
    main()
